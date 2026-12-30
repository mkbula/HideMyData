import Foundation
import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
internal import UniformTypeIdentifiers

@Observable
@MainActor
final class ImageRedactor {
    enum Phase: Equatable {
        case empty
        case loaded
        case detecting
        case redacted(spanCount: Int, rectCount: Int)
        case saved(URL)
        case failed(String)
    }

    var phase: Phase = .empty
    var image: CGImage?
    var sourceURL: URL?
    var sourceUTI: UTType?
    var redactionRects: [CGRect] = []  // image-pixel coords, origin top-left
    var redactionStyle: RedactionStyle = .blackRectangle
    var editingMode: EditingMode = .view

    /// Set when detection could not read or check the image in full.
    private(set) var unreadableReason: String?
    /// Whether the user closed the warning about `unreadableReason`. Export still asks.
    var isWarningDismissed = false
    /// What detection is doing right now.
    private(set) var progress: String?

    var unreadableWarning: String? { unreadableReason }

    private var sourceImageProperties: [CFString: Any]?
    private var detectionTask: Task<Void, Never>?
    private var detectionGeneration = 0
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    var statusText: String {
        switch phase {
        case .empty: return "No image"
        case .loaded:
            if redactionRects.isEmpty { return "Loaded" }
            return "\(redactionRects.count) rectangle\(redactionRects.count == 1 ? "" : "s")"
        case .detecting: return "Detecting PII…"
        case .redacted(_, let r):
            return "\(r) redaction\(r == 1 ? "" : "s")"
        case .saved(let url): return "Saved → \(url.lastPathComponent)"
        case .failed(let m): return "Failed: \(m)"
        }
    }

    var hasRedactions: Bool { !redactionRects.isEmpty }
    var canDetect: Bool { image != nil && phase != .detecting }

    var pixelSize: CGSize {
        guard let image else { return .zero }
        return CGSize(width: image.width, height: image.height)
    }

    // MARK: - Open / Save

    @discardableResult
    func openImage() -> Bool {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return loadImage(from: url)
    }

    @discardableResult
    func loadImage(from url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = normalizedCGImage(from: src) else {
            phase = .failed("Could not open image \(url.lastPathComponent)")
            return false
        }
        let utiString = CGImageSourceGetType(src) as String? ?? ""
        let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        ingest(cg: cg, sourceURL: url, uti: UTType(utiString) ?? .png, properties: properties)
        return true
    }

    @discardableResult
    func loadImage(data: Data, originalURL: URL) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = normalizedCGImage(from: src) else {
            phase = .failed("Could not open image \(originalURL.lastPathComponent)")
            return false
        }
        let utiString = CGImageSourceGetType(src) as String? ?? ""
        let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        ingest(cg: cg, sourceURL: originalURL, uti: UTType(utiString) ?? .png, properties: properties)
        return true
    }

    private func normalizedCGImage(from source: CGImageSource) -> CGImage? {
        guard let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let raw = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        guard raw != 1, let orientation = CGImagePropertyOrientation(rawValue: raw) else {
            return cg
        }
        let ci = CIImage(cgImage: cg).oriented(orientation)
        return Self.ciContext.createCGImage(ci, from: ci.extent)
    }

    private func ingest(cg: CGImage, sourceURL: URL, uti: UTType, properties: [CFString: Any]?) {
        cancelDetection()
        self.image = cg
        self.sourceURL = sourceURL
        self.sourceUTI = uti
        self.sourceImageProperties = properties
        self.redactionRects = []
        self.unreadableReason = nil
        self.isWarningDismissed = false
        self.phase = .loaded
    }

    func save() {
        guard image != nil, phase != .detecting else { return }
        if let warning = unreadableWarning, !ExportWarning.confirm(warning) { return }
        let outUTI = sourceUTI ?? .png
        let panel = NSSavePanel()
        let exportAccessory = ExportOptionsAccessoryView()
        panel.allowedContentTypes = [outUTI]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedSaveName(uti: outUTI)
        panel.accessoryView = exportAccessory
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if writeRedacted(to: url, uti: outUTI, options: exportAccessory.options) {
            phase = .saved(url)
        } else {
            phase = .failed("Could not write redacted image")
        }
    }

    // MARK: - Detection

    func detectAndRedact(using detector: PIIDetector) {
        cancelDetection()
        detectionTask = Task { [weak self] in
            await self?.runDetection(using: detector)
        }
    }

    func cancelDetection() {
        detectionGeneration += 1
        progress = nil
        detectionTask?.cancel()
        detectionTask = nil
    }

    private func isCurrentRun(_ runID: Int) -> Bool {
        !Task.isCancelled && detectionGeneration == runID
    }

    func runDetection(using detector: PIIDetector) async {
        guard let cg = image else { return }
        detectionGeneration += 1
        let runID = detectionGeneration
        redactionRects.removeAll()
        unreadableReason = nil
        isWarningDismissed = false
        phase = .detecting
        defer { if detectionGeneration == runID { progress = nil } }
        if !OCREngine.isPrepared {
            progress = "Getting text recognition ready. This can take a minute or two after an update…"
            await OCREngine.prepare()
            guard isCurrentRun(runID) else { return }
        }
        progress = "Checking the image…"

        var frame = PageFrame(bounds: CGRect(origin: .zero, size: pixelSize), rotation: 0)
        var ocr: OCRPage
        do {
            ocr = try await OCREngine.recognize(cg)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentRun(runID) else { return }
            unreadableReason = "This image couldn't be read"
            phase = .failed("OCR failed")
            return
        }
        guard isCurrentRun(runID) else { return }

        var workingImage = cg
        let readable = frame.uprighted(for: ocr.directions(imageSize: pixelSize))
        if readable.rotation != frame.rotation {
            if let turned = readable.upright(cg) {
                do {
                    ocr = try await OCREngine.recognize(turned)
                    frame = readable
                    workingImage = turned
                } catch is CancellationError {
                    return
                } catch {
                    unreadableReason = "Part of this image couldn't be read"
                }
            } else {
                unreadableReason = "Part of this image couldn't be read"
            }
        }
        guard isCurrentRun(runID) else { return }

        if ocr.combinedText.isEmpty {
            if OCREngine.hasInk(cg) { unreadableReason = "No text could be read in this image" }
            phase = .redacted(spanCount: 0, rectCount: 0)
            return
        }

        var ocrPages = [ocr]
        do {
            ocrPages += try await OCREngine.recognizeBands(workingImage)
        } catch is CancellationError {
            return
        } catch {
            unreadableReason = "Part of this image couldn't be read"
        }
        guard isCurrentRun(runID) else { return }

        let runs = ocrPages.flatMap(\.runs)
        var tracer = IdentifierTracer()
        var names = NameFinder(documentRuns: runs)
        let spanResult: (count: Int, people: [String])
        do {
            spanResult = try await detectSpans(in: ocrPages, frame: frame, using: detector, tracer: &tracer, runID: runID)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrentRun(runID) else { return }
            unreadableReason = "Detection failed before this image could be checked"
            phase = .failed("Inference error: \(error.localizedDescription)")
            return
        }
        guard isCurrentRun(runID) else { return }

        spanResult.people.forEach { names.confirm($0) }
        var found = RunScanner.rects(in: runs, tracer: &tracer) + names.captionedRects(in: runs)
        found += tracer.rects(in: runs + TextRun.joiningSplitDigits(runs)) + names.tracedRects(in: runs)
        for rect in found.map({ pixelRect(fromDisplay: $0, in: frame) })
            where !redactionRects.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(rect) }) {
            redactionRects.append(rect)
        }
        phase = .redacted(spanCount: spanResult.count, rectCount: redactionRects.count)
    }

    private func detectSpans(
        in ocrPages: [OCRPage], frame: PageFrame, using detector: PIIDetector,
        tracer: inout IdentifierTracer, runID: Int
    ) async throws -> (count: Int, people: [String]) {
        var covered: [(text: String, rect: CGRect)] = []
        var totalSpans = 0
        var people: [String] = []
        for ocrPage in ocrPages {
            let fresh = ocrPage.lines(notCoveredBy: covered) { frame.pageRect(fromDisplay: $0) }
            guard !fresh.combinedText.isEmpty else { continue }
            covered += fresh.runs.map { ($0.text, frame.pageRect(fromDisplay: $0.box)) }
            let input = OCRNormalizer.normalize(fresh.combinedText)
            guard isCurrentRun(runID) else { throw CancellationError() }
            let result = await detector.detect(input.text)
            guard isCurrentRun(runID) else { throw CancellationError() }
            let spans = try result.get()
            totalSpans += spans.count
            for span in spans {
                tracer.confirm(span)
                if span.isConfidentName { people.append(span.text) }
                let (origStart, origEnd) = OCRNormalizer.translateRange(
                    start: span.start, end: span.end, map: input.offsetMap, originalCount: fresh.combinedText.count
                )
                for norm in fresh.normalizedBoxes(start: origStart, end: origEnd) {
                    let rect = pixelRect(fromDisplay: OCRPage.padded(norm), in: frame)
                    if !redactionRects.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(rect) }) {
                        redactionRects.append(rect)
                    }
                }
            }
        }
        return (totalSpans, people)
    }

    func clearRedactions() {
        cancelDetection()
        redactionRects.removeAll()
        unreadableReason = nil
        if image != nil { phase = .loaded }
    }

    func addRedaction(rect: CGRect) {
        redactionRects.append(rect)
        switch phase {
        case .loaded, .redacted:
            phase = .redacted(spanCount: 0, rectCount: redactionRects.count)
        default:
            break
        }
    }

    func removeRedaction(at index: Int) {
        guard redactionRects.indices.contains(index) else { return }
        redactionRects.remove(at: index)
        if redactionRects.isEmpty, image != nil {
            phase = .loaded
        } else if case .redacted = phase {
            phase = .redacted(spanCount: 0, rectCount: redactionRects.count)
        }
    }

    // MARK: - Helpers

    private func pixelRect(fromDisplay norm: CGRect, in frame: PageFrame) -> CGRect {
        let p = frame.pageRect(fromDisplay: norm)
        return CGRect(x: p.minX, y: pixelSize.height - p.maxY, width: p.width, height: p.height)
    }

    private func writeRedacted(to url: URL, uti: UTType, options: ExportOptions) -> Bool {
        guard let cg = image else { return false }
        guard let baked = bakeRedactions(into: cg) else { return false }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, baked, imageProperties(for: uti, options: options))
        return CGImageDestinationFinalize(dest)
    }

    private func imageProperties(for uti: UTType, options: ExportOptions) -> CFDictionary? {
        var properties = options.removeMetadata ? [:] : sourceImageProperties ?? [:]
        properties[kCGImagePropertyOrientation] = 1

        if options.removeMetadata {
            if uti.conforms(to: .png) {
                properties[kCGImagePropertyPNGDictionary] = [:] as CFDictionary
            } else if uti.conforms(to: .jpeg) {
                properties[kCGImagePropertyJFIFDictionary] = [:] as CFDictionary
            } else if uti.conforms(to: .tiff) {
                properties[kCGImagePropertyTIFFDictionary] = [:] as CFDictionary
            }
        }

        return properties as CFDictionary
    }

    private func bakeRedactions(into image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let flippedRects = redactionRects.map { r in
            CGRect(x: r.minX, y: CGFloat(height) - r.maxY, width: r.width, height: r.height)
                .insetBy(dx: -2, dy: -2)
        }

        switch redactionStyle {
        case .blackRectangle:
            ctx.setFillColor(NSColor.black.cgColor)
            for r in flippedRects { ctx.fill(r) }

        case .blur:
            guard let snapshot = ctx.makeImage(),
                  let blurred = gaussianBlurred(snapshot) else { return nil }
            for r in flippedRects {
                ctx.saveGState()
                ctx.clip(to: r)
                ctx.draw(blurred, in: CGRect(x: 0, y: 0, width: width, height: height))
                ctx.restoreGState()
            }
        }

        return ctx.makeImage()
    }

    private func gaussianBlurred(_ sharp: CGImage) -> CGImage? {
        let sharpCI = CIImage(cgImage: sharp)
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = sharpCI
        blur.radius = Float(min(sharp.width, sharp.height)) * 0.02
        guard let blurredCI = blur.outputImage?.cropped(to: sharpCI.extent) else { return nil }
        return Self.ciContext.createCGImage(blurredCI, from: blurredCI.extent)
    }

    private func suggestedSaveName(uti: UTType) -> String {
        let base = sourceURL?.deletingPathExtension().lastPathComponent ?? "image"
        let ext = uti.preferredFilenameExtension ?? "png"
        return "\(base)-redacted.\(ext)"
    }
}
