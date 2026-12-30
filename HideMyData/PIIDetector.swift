import Foundation
import MLX
@preconcurrency import OpenMedKit

struct DetectedSpan: Identifiable, Equatable {
    let id = UUID()
    let category: String
    let text: String
    let start: Int
    let end: Int
    let confidence: Float
}

@Observable
@MainActor
final class PIIDetector {
    enum Phase: Equatable {
        case needsDownload
        case downloading(downloaded: Int64, total: Int64)
        case loadingModel
        case warmingUp
        case ready
        case running
        case failed(String)
    }

    var phase: Phase

    private var openmed: OpenMed?
    private var activeDetections = 0
    private var inferenceBusy = false
    private var pendingWaiters: [CheckedContinuation<Void, Never>] = []

    static let modelRepoID = "OpenMed/privacy-filter-mlx-8bit"
    static let modelURL = URL(string: "https://huggingface.co/\(modelRepoID)")!

    private static func defaultCacheRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent("HideMyData", isDirectory: true)
            .appendingPathComponent("ModelCache", isDirectory: true)
    }

    /// The library defaults to 512 and drops the rest without an error. Far above what one `TextChunker` chunk needs.
    private static let maxTokens = 8192

    private let cacheRoot: URL

    init(cacheRoot: URL? = nil) {
        let root = cacheRoot ?? Self.defaultCacheRoot()
        self.cacheRoot = root
        let state: OpenMedMLXModelCacheState =
            (try? OpenMedModelStore.mlxModelCacheState(
                repoID: Self.modelRepoID,
                cacheDirectory: root
            )) ?? .missing
        self.phase = (state == .ready) ? .loadingModel : .needsDownload
    }

    var statusText: String {
        switch phase {
        case .needsDownload: "Model not downloaded"
        case .downloading(let downloaded, let total): Self.downloadStatus(downloaded: downloaded, total: total)
        case .loadingModel: "Loading model…"
        case .warmingUp: "Warming up…"
        case .ready: "Ready"
        case .running: "Running…"
        case .failed(let message): "Failed: \(message)"
        }
    }

    private static func downloadStatus(downloaded: Int64, total: Int64) -> String {
        let downloadedStr = downloaded.formatted(.byteCount(style: .file))
        guard total > 0 else { return "Downloading… \(downloadedStr) so far" }
        let totalStr = total.formatted(.byteCount(style: .file))
        let pct = (Double(downloaded) / Double(total))
            .formatted(.percent.precision(.fractionLength(0)))
        return "Downloading… \(downloadedStr) / \(totalStr) (\(pct))"
    }

    var isReady: Bool {
        switch phase {
        case .ready, .running: true
        default: false
        }
    }

    var isBusy: Bool {
        switch phase {
        case .loadingModel, .warmingUp, .running, .downloading: return true
        default: return false
        }
    }

    // MARK: - Lifecycle

    func loadIfCached() async {
        ensureCacheDirectoryExists()
        if case .loadingModel = phase {
            await loadCachedModel()
        }
    }

    func startDownload() async {
        ensureCacheDirectoryExists()
        phase = .downloading(downloaded: 0, total: 0)

        let downloader = ModelDownloader(repoID: Self.modelRepoID, cacheRoot: cacheRoot)
        downloader.onProgress = { [weak self] downloaded, total in
            guard let self else { return }
            self.phase = .downloading(downloaded: downloaded, total: total)
        }

        do {
            _ = try await downloader.download()
            await loadCachedModel()
        } catch {
            phase = .failed("Download failed: \(error.localizedDescription)")
        }
    }

    private func loadCachedModel() async {
        phase = .loadingModel
        do {
            let modelURL = try await OpenMedModelStore.downloadMLXModel(repoID: Self.modelRepoID, cacheDirectory: cacheRoot)
            // By default MLX keeps every buffer it has used, which grows to several GB over a long document.
            Memory.cacheLimit = 64 * 1024 * 1024
            openmed = try OpenMed(backend: .mlx(modelDirectoryURL: modelURL), maxSeqLength: Self.maxTokens)
            await warmUp()
        } catch {
            phase = .failed("Load failed: \(error.localizedDescription)")
        }
    }

    private func warmUp() async {
        phase = .warmingUp
        let model = openmed
        _ = await runOnBackground { try? model?.extractPII("Warm up.", confidenceThreshold: 0.5, useSmartMerging: false) }
        phase = .ready
    }

    // MARK: - Inference

    func detect(_ text: String) async -> Result<[DetectedSpan], Error> {
        guard let model = openmed else {
            return .failure(HMDError.message("Detector not loaded"))
        }
        await acquireInferenceSlot()
        defer { releaseInferenceSlot() }

        activeDetections += 1
        phase = .running
        defer {
            activeDetections -= 1
            if activeDetections == 0, phase == .running { phase = .ready }
        }

        return await runOnBackground {
            do {
                var spans = PatternMatcher.detect(text)
                for chunk in TextChunker.chunks(text) {
                    let entities = try model.extractPII(chunk.text, confidenceThreshold: 0.4, useSmartMerging: false)
                    for entity in entities {
                        let rest = String(chunk.text.dropFirst(entity.end).prefix(4))
                        let text = SpanTrimmer.withoutTrailingAmount(entity.text, followedBy: rest)
                        let start = entity.start + chunk.offset
                        let end = entity.end + chunk.offset - (entity.text.count - text.count)
                        let span = DetectedSpan(category: entity.label, text: text, start: start, end: end, confidence: entity.confidence)
                        // Chunks overlap, so keep the higher-confidence detection at the same span.
                        if let existing = spans.firstIndex(where: { $0.start == start && $0.end == end }) {
                            if span.confidence > spans[existing].confidence { spans[existing] = span }
                            continue
                        }
                        spans.append(span)
                    }
                }
                return .success(spans)
            } catch {
                return .failure(error)
            }
        }
    }

    // MARK: - Helpers

    private func acquireInferenceSlot() async {
        if !inferenceBusy {
            inferenceBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            pendingWaiters.append(continuation)
        }
    }

    private func releaseInferenceSlot() {
        if pendingWaiters.isEmpty {
            inferenceBusy = false
        } else {
            pendingWaiters.removeFirst().resume()
        }
    }

    private func runOnBackground<T: Sendable>(_ work: @Sendable @escaping () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    private func ensureCacheDirectoryExists() {
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    }
}

/// The model sometimes runs an ID together with the dollar amount in the next column.
nonisolated enum SpanTrimmer {
    static func withoutTrailingAmount(_ text: String, followedBy rest: String) -> String {
        let centsFollow = rest.range(of: #"^\.\d{2}(?!\d)"#, options: .regularExpression) != nil
        let amount = centsFollow ? #"(?<=\d)\s+\$?[\d,]+$"# : #"(?<=\d)\s+\$?[\d,]+\.\d{2}\s*$"#
        guard let range = text.range(of: amount, options: .regularExpression) else { return text }
        let prefix = String(text[..<range.lowerBound])
        // Never chop digits off an ID unless the remaining prefix is still a full ID.
        guard prefix.filter(\.isNumber).count >= 7 else { return text }
        let suffix = text[range]
        let lastTokenDigits = prefix.split(whereSeparator: \.isWhitespace).last?.filter(\.isNumber).count ?? 0
        if centsFollow, lastTokenDigits < 7, !suffix.contains("$"), !suffix.contains(",") { return text }
        return prefix
    }
}

enum HMDError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let s) = self { return s }
        return nil
    }
}
