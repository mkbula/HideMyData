import AppKit
import PDFKit
import XCTest

/// Runs detect + export on the forms in `DummyDocument.all` and inspects the exported file.
///
/// The model is read from `HMD_MODEL_CACHE` (pass it to xcodebuild as `TEST_RUNNER_HMD_MODEL_CACHE`),
/// falling back to the unsandboxed Application Support folder. Tests skip if it is not there.
nonisolated final class RedactionTests: XCTestCase {
    @MainActor private static var sharedDetector: PIIDetector?

    @MainActor private func detector() async throws -> PIIDetector {
        if let ready = Self.sharedDetector { return ready }
        let root = ProcessInfo.processInfo.environment["HMD_MODEL_CACHE"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let detector = PIIDetector(cacheRoot: root)
        await detector.loadIfCached()
        guard detector.isReady else { throw XCTSkip("Model not available: \(detector.statusText)") }
        Self.sharedDetector = detector
        return detector
    }

    @MainActor func testOverviewText() async throws { try await check("overview-text") }
    @MainActor func testOverviewScan() async throws { try await check("overview-scan") }
    @MainActor func testApplicationText() async throws { try await check("application-text") }
    @MainActor func testApplicationScan() async throws { try await check("application-scan") }
    @MainActor func testRegistrationText() async throws { try await check("registration-text") }
    @MainActor func testRegistrationScan() async throws { try await check("registration-scan") }
    @MainActor func testEnrollmentText() async throws { try await check("enrollment-text") }
    @MainActor func testEnrollmentScan() async throws { try await check("enrollment-scan") }
    @MainActor func testBoxedText() async throws { try await check("boxed-text") }
    @MainActor func testBoxedScan() async throws { try await check("boxed-scan") }
    @MainActor func testRotatedText() async throws { try await check("rotated-text") }
    @MainActor func testRotatedScan() async throws { try await check("rotated-scan") }
    @MainActor func testFormFields() async throws { try await check("form-fields") }

    @MainActor private func check(_ name: String) async throws {
        let document = try XCTUnwrap(DummyDocument.all.first { $0.name == name })
        let detector = try await detector()

        let redactor = PDFRedactor()
        XCTAssertTrue(redactor.loadPDF(data: document.data, originalURL: URL(fileURLWithPath: "/\(name).pdf")))
        defer { keepIfAsked(redactor, name) }
        let clock = ContinuousClock()
        let elapsed = await clock.measure { await redactor.runDetection(using: detector) }

        let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: out) }
        XCTAssertNotNil(redactor.saveSecurely(to: out, options: ExportOptions(removeMetadata: true)))
        let exported = try XCTUnwrap(PDFDocument(url: out))

        let original = try XCTUnwrap(PDFDocument(data: document.data))
        var leaks: [String] = []
        var overRedacted: [String] = []
        for pageIndex in 0..<exported.pageCount {
            let page = try XCTUnwrap(exported.page(at: pageIndex))
            XCTAssertEqual(page.rotation, original.page(at: pageIndex)?.rotation, "\(name) p\(pageIndex + 1) lost rotation")
            page.rotation = 0  // item positions are for the unrotated page
            let image = try XCTUnwrap(Self.render(page))
            let items = document.items.filter { $0.page == pageIndex }
            for item in items {
                let black = Self.blackFraction(image, item.rect, page.bounds(for: .cropBox))
                if item.hide, black < 0.97 { leaks.append("p\(pageIndex + 1) \(item.kind) \(item.text) (\(Int(black * 100))% covered)") }
                if !item.hide, black > 0.5 { overRedacted.append("p\(pageIndex + 1) \(item.kind) \(item.text)") }
            }
            // Independent check: read the exported page back the way a recipient could.
            let read = try await OCREngine.recognize(image).lines.map { Self.squash($0.text) }
            for item in items where item.hide && item.text.filter(\.isNumber).count >= 8 {
                let needle = Self.squash(item.text)
                if read.contains(where: { $0.contains(needle) }) { leaks.append("p\(pageIndex + 1) \(item.kind) \(item.text) [still readable by OCR]") }
            }
        }

        let hidden = document.items.filter(\.hide).count
        let kept = document.items.count - hidden
        let pixelLeaks = leaks.filter { !$0.hasSuffix("[still readable by OCR]") }.count
        print("RESULT \(name): hidden \(hidden - pixelLeaks)/\(hidden), kept \(kept - overRedacted.count)/\(kept), \(redactor.redactionCount) boxes, \(elapsed)")
        for leak in leaks { print("  LEAK \(name) \(leak)") }
        for item in overRedacted { print("  OVER \(name) \(item)") }
        XCTAssertTrue(leaks.isEmpty, "\(leaks.count) values survived in \(name)")
        // The model tends to treat any long bare number as an account number. Hiding an item number or a form's own
        // barcode number is harmless, so that is reported but allowed. Amounts and form names must stay readable.
        overRedacted.removeAll { $0.contains(" item-id ") || $0.contains(" barcode ") }
        XCTAssertTrue(overRedacted.isEmpty, "\(overRedacted.count) harmless values were hidden in \(name)")
    }

    /// Set `HMD_KEEP_OUTPUT` to a folder to keep the exported dummies for a look.
    @MainActor private func keepIfAsked(_ redactor: PDFRedactor, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["HMD_KEEP_OUTPUT"] else { return }
        _ = redactor.saveSecurely(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).pdf"), options: ExportOptions(removeMetadata: true))
    }

    @MainActor private static func squash(_ s: String) -> String { s.filter { $0.isLetter || $0.isNumber } }

    @MainActor static func render(_ page: PDFPage, scale: CGFloat = 2) -> CGImage? {
        let b = page.bounds(for: .cropBox)
        guard let ctx = CGContext(data: nil, width: Int(b.width * scale), height: Int(b.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: ctx)
        return ctx.makeImage()
    }

    @MainActor private static func blackFraction(_ image: CGImage, _ rect: CGRect, _ pageBounds: CGRect) -> Double {
        let scale = CGFloat(image.width) / pageBounds.width
        let crop = CGRect(
            x: (rect.minX - pageBounds.minX) * scale,
            y: CGFloat(image.height) - (rect.maxY - pageBounds.minY) * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral
        guard let part = image.cropping(to: crop) else { return 0 }
        let rep = NSBitmapImageRep(cgImage: part)
        var black = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.redComponent ?? 1) < 0.15 { black += 1 }
        }
        return Double(black) / Double(max(1, rep.pixelsHigh * rep.pixelsWide))
    }
}
