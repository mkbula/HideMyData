import CoreGraphics
import CoreText
import Foundation
import Vision

struct OCRLine {
    let text: String
    let candidate: RecognizedText
}

struct OCRPage {
    let lines: [OCRLine]
    let combinedText: String
    /// The part of the page this was read from, as fractions of the page from the bottom left.
    let region: CGRect
    private let lineStartOffsets: [Int]  // char offset in combinedText where each line starts

    init(lines: [OCRLine], region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
        self.lines = lines
        self.region = region
        var combined = ""
        var starts: [Int] = []
        for (i, line) in lines.enumerated() {
            starts.append(combined.count)
            combined += line.text
            if i < lines.count - 1 { combined += "\n" }
        }
        self.combinedText = combined
        self.lineStartOffsets = starts
    }

    func normalizedBoxes(start: Int, end: Int) -> [CGRect] {
        guard start >= 0, end <= combinedText.count, start < end else { return [] }
        var rects: [CGRect] = []
        for (i, line) in lines.enumerated() {
            let lineStart = lineStartOffsets[i]
            let lineEnd = lineStart + line.text.count
            let lo = max(start, lineStart)
            let hi = min(end, lineEnd)
            guard lo < hi else { continue }

            let localStartOffset = lo - lineStart
            let localEndOffset = hi - lineStart
            let s = line.text.index(line.text.startIndex, offsetBy: localStartOffset)
            let e = line.text.index(line.text.startIndex, offsetBy: localEndOffset)
            if let region = line.candidate.boundingBox(for: s..<e) {
                rects.append(onPage(region.boundingBox.cgRect))
            }
        }
        return rects
    }

    private func onPage(_ r: CGRect) -> CGRect {
        CGRect(x: region.minX + r.minX * region.width, y: region.minY + r.minY * region.height, width: r.width * region.width, height: r.height * region.height)
    }
}

extension OCRPage {
    /// Vision's boxes hug the glyphs and can clip the first or last one, so grow them a little.
    static func padded(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: -rect.height * 0.35, dy: -rect.height * 0.12)
    }

    var runs: [TextRun] {
        var start = 0
        return lines.map { line in
            let lineStart = start
            let count = line.text.count
            start += count + 1
            let box = normalizedBoxes(start: lineStart, end: lineStart + count).first ?? .zero
            return TextRun(text: line.text, box: box) { range in
                guard range.lowerBound >= 0, range.upperBound <= count else { return nil }
                return self.normalizedBoxes(start: lineStart + range.lowerBound, end: lineStart + range.upperBound).first.map(Self.padded)
            }
        }
    }

    /// Which way each longer line runs, from its first letter to its last, for an image of the given size.
    func directions(imageSize: CGSize) -> [CGVector] {
        lines.filter { $0.text.count >= 5 }.compactMap { line in
            guard let region = line.candidate.boundingBox(for: line.text.startIndex..<line.text.endIndex) else { return nil }
            return CGVector(
                dx: (region.topRight.x - region.topLeft.x) * imageSize.width,
                dy: (region.topRight.y - region.topLeft.y) * imageSize.height
            )
        }
    }

    /// The lines whose text is not already covered at the same place on the page.
    func lines(notCoveredBy covered: [(text: String, rect: CGRect)], toPageRect: (CGRect) -> CGRect) -> OCRPage {
        var kept: [OCRLine] = []
        var offset = 0
        for line in lines {
            let count = line.text.count
            let box = normalizedBoxes(start: offset, end: offset + count).first ?? .zero
            offset += count + 1
            let squashed = Self.squash(line.text)
            guard !squashed.isEmpty else { continue }
            let pageRect = toPageRect(box)
            let nearby = covered
                .filter { $0.rect.insetBy(dx: -6, dy: -6).intersects(pageRect) }
                .sorted { $0.rect.minX < $1.rect.minX }
            let nearbyText = Self.squash(nearby.map(\.text).joined(separator: " "))
            if !nearbyText.contains(squashed) {
                kept.append(line)
            }
        }
        return OCRPage(lines: kept, region: region)
    }

    private static func squash(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

enum OCREngine {
    /// Set once a read has failed every retry, so a lasting fault does not slow down every page.
    private static var keepsFailing = false
    private static var preparation: Task<Void, Never>?
    private(set) static var isPrepared = false

    /// macOS compiles Vision's text model the first time a new build of the app uses it, which can take
    /// a minute or more. Doing that at launch means the first document does not have to wait for all of it.
    static func prepare() async {
        if preparation == nil {
            preparation = Task {
                if let sample = sampleImage() { _ = try? await recognize(sample) }
                isPrepared = true
            }
        }
        await preparation?.value
    }

    static func recognize(_ image: CGImage) async throws -> OCRPage {
        do {
            let page = try await retrying(attempts: keepsFailing ? 1 : 3) { attempt in
                // The CPU is as fast as the Neural Engine here and compiles sooner. The last try lets Vision choose.
                try await perform(on: image, cpuOnly: attempt < 3)
            }
            keepsFailing = false
            return page
        } catch let error as CancellationError {
            throw error
        } catch {
            keepsFailing = true
            throw error
        }
    }

    /// Runs `work`, passing the attempt number from 1, until it succeeds or the attempts run out.
    static func retrying<T>(attempts: Int, delay: Duration = .seconds(1), _ work: (Int) async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                return try await work(attempt)
            } catch let error as CancellationError {
                throw error
            } catch {
                guard attempt < attempts else { throw error }
                try await Task.sleep(for: delay * attempt)
                attempt += 1
            }
        }
    }

    private static func sampleImage() -> CGImage? {
        guard let ctx = CGContext(data: nil, width: 1224, height: 1584, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        for line in 0..<20 {
            let text = NSAttributedString(string: "Sample line \(line) with a few words and 12345", attributes: [.init(kCTFontAttributeName as String): font])
            ctx.textPosition = CGPoint(x: 100, y: 1400 - line * 60)
            CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
        }
        return ctx.makeImage()
    }

    /// Reads the page again in three overlapping bands. Vision sometimes skips a perfectly legible
    /// number on a full page and finds it in a smaller crop.
    static func recognizeBands(_ image: CGImage) async throws -> [OCRPage] {
        let overlap: CGFloat = 0.05
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        var parts: [(image: CGImage, region: CGRect)] = []
        for band in 0..<3 {
            let bottom = max(0, CGFloat(band) / 3 - overlap)
            let top = min(1, CGFloat(band + 1) / 3 + overlap)
            let height = CGFloat(image.height)
            let rawCrop = CGRect(x: 0, y: (1 - top) * height, width: CGFloat(image.width), height: (top - bottom) * height).integral
            let crop = rawCrop.intersection(bounds)
            guard !crop.isEmpty, let part = image.cropping(to: crop) else {
                throw HMDError.message("Could not crop image band for OCR")
            }
            parts.append((part, CGRect(x: 0, y: 1 - crop.maxY / height, width: 1, height: crop.height / height)))
        }
        async let top = recognize(parts[2].image)
        async let middle = recognize(parts[1].image)
        async let bottom = recognize(parts[0].image)
        let read = try await [bottom, middle, top]
        return zip(read, parts).map { OCRPage(lines: $0.lines, region: $1.region) }
    }

    private static func perform(on image: CGImage, cpuOnly: Bool) async throws -> OCRPage {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        if cpuOnly {
            for (stage, devices) in request.supportedComputeStageDevices {
                let cpu = devices.first { if case .cpu = $0 { true } else { false } }
                if let cpu { request.setComputeDevice(cpu, for: stage) }
            }
        }

        let observations = try await request.perform(on: image)
        let lines: [OCRLine] = observations.compactMap { obs in
            guard let candidate = obs.topCandidates(1).first else { return nil }
            return OCRLine(text: candidate.string, candidate: candidate)
        }
        return OCRPage(lines: lines)
    }

    /// Whether an image has anything printed on it. Tells a blank page from one OCR could not read.
    static func hasInk(_ image: CGImage) -> Bool {
        let width = 300
        let height = max(1, image.height * width / max(1, image.width))
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return true }
        var histogram = [Int](repeating: 0, count: 256)
        for p in pixels { histogram[Int(p)] += 1 }
        let background = histogram.enumerated().max(by: { $0.element < $1.element })?.offset ?? 255
        return pixels.lazy.filter { abs(Int($0) - background) > 25 }.count > 15
    }
}
