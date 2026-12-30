import CoreGraphics
import Foundation
import Vision

struct OCRLine {
    let text: String
    let candidate: RecognizedText
}

struct OCRPage {
    let lines: [OCRLine]
    let combinedText: String
    private let lineStartOffsets: [Int]  // char offset in combinedText where each line starts

    init(lines: [OCRLine]) {
        self.lines = lines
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
                rects.append(region.boundingBox.cgRect)
            }
        }
        return rects
    }
}

enum OCREngine {
    /// Set once a read has failed every retry, so a lasting fault does not slow down every page.
    private static var keepsFailing = false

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
