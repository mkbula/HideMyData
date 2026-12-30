import PDFKit
import XCTest

/// Fast tests for the detection rules. They need neither the model nor OCR.
nonisolated final class DetectionRuleTests: XCTestCase {
    private struct ReadFailure: Error {}

    @MainActor func testOCRRetriesAfterAFailure() async throws {
        var calls: [Int] = []
        let result = try await OCREngine.retrying(attempts: 3, delay: .zero) { attempt in
            calls.append(attempt)
            if attempt < 3 { throw ReadFailure() }
            return "read"
        }
        XCTAssertEqual(result, "read")
        XCTAssertEqual(calls, [1, 2, 3])
    }

    @MainActor func testOCRGivesUpAfterTheLastAttempt() async {
        var calls = 0
        do {
            try await OCREngine.retrying(attempts: 2, delay: .zero) { _ in calls += 1; throw ReadFailure() }
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error is ReadFailure)
        }
        XCTAssertEqual(calls, 2)
    }

    @MainActor private func run(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat = 0.2) -> TextRun {
        let box = CGRect(x: x, y: y, width: width, height: 0.012)
        let count = CGFloat(max(1, text.count))
        return TextRun(text: text, box: box) { range in
            CGRect(x: x + width * CGFloat(range.lowerBound) / count, y: y, width: width * CGFloat(range.count) / count, height: 0.012)
        }
    }

    @MainActor private func values(_ runs: [TextRun], _ kind: LabelRules.Kind) -> [String] {
        LabelRules.hits(in: runs).filter { $0.kind == kind }.map(\.value)
    }

    // MARK: - Patterns

    func testPatternsMatchUSFormats() {
        let samples = [
            "987-65-4320", "987 65 4320", "987 - 65 - 4320", "987–65–4320", "9 8 7 6 5 4 3 2 0", "9|8|7|6|5|4|3|2|0", "XXX-XX-4320",
            "00-1234567", "P00000017", "(202) 555-0147", "202-555-0147", "202.555.0147", "202 555-0147", "75001-0199"
        ]
        for sample in samples {
            let found = PatternMatcher.detect("before \(sample) after").map(\.text)
            XCTAssertTrue(found.contains(sample), "\(sample) not found, got \(found)")
        }
        let csvFound = PatternMatcher.detect("987-65-4320,987-65-4321").map(\.text)
        XCTAssertEqual(csvFound, ["987-65-4320", "987-65-4321"])
        XCTAssertTrue(PatternMatcher.detect("SSN-987-65-4320").map(\.text).contains("987-65-4320"))
    }

    func testPatternsLeaveAmountsAndCodesAlone() {
        for sample in [
            "15,000-17,000", "$1,234,567.89", "Form A (2099)", "9900110056", "990129990010",
            "20 Lot 313370000", "2099 1234 5678", "12/31/2099", "1 2 3 4 5 6 7 8 9"
        ] {
            XCTAssertEqual(PatternMatcher.detect("before \(sample) after").map(\.text), [], sample)
        }
    }

    func testAmountInNextColumnIsNotPartOfTheID() {
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("987654324 3120", followedBy: ".00\nLittle"), "987654324")
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("987654324 $3,120.00", followedBy: "\n"), "987654324")
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("987 65 4320", followedBy: "\n"), "987 65 4320")
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("987 65 4320", followedBy: ". Next"), "987 65 4320")
        // Never strip digits off a spaced SSN, credit card, phone, or dotted sub-account ID.
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("987 65 4320", followedBy: ".05\n"), "987 65 4320")
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("4532 1234 5678 9010", followedBy: ".00"), "4532 1234 5678 9010")
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("1234 567890.01", followedBy: "\n"), "1234 567890.01")
        XCTAssertEqual(SpanTrimmer.withoutTrailingAmount("202 555 0147", followedBy: ".01 "), "202 555 0147")
    }

    // MARK: - Labels

    @MainActor func testBareNumberBelowLabel() {
        let runs = [run("Your social security number", x: 0.72, y: 0.87), run("987654320", x: 0.75, y: 0.85, width: 0.1)]
        XCTAssertEqual(values(runs, .ssn), ["987654320"])
    }

    @MainActor func testBareNumberBesideLabelAndInTableColumn() {
        XCTAssertEqual(values([run("Enter your SSN", x: 0.2, y: 0.9), run("987654320", x: 0.5, y: 0.9)], .ssn), ["987654320"])
        let table = [run("Social security number", x: 0.6, y: 0.5), run("987654322", x: 0.61, y: 0.47), run("987654323", x: 0.61, y: 0.45)]
        XCTAssertEqual(values(table, .ssn), ["987654322", "987654323"])
    }

    @MainActor func testUnlabelledNineDigitsAreNotAnSSN() {
        let runs = [run("Your social security number", x: 0.72, y: 0.87), run("20 Lot 313370000", x: 0.05, y: 0.5)]
        XCTAssertEqual(values(runs, .ssn), [])
    }

    @MainActor func testOCRLetterConfusionIsRepaired() {
        XCTAssertEqual(values([run("Social security number 98765432O", x: 0.1, y: 0.5, width: 0.5)], .ssn), ["987654320"])
    }

    @MainActor func testBankAndLicenseNumbers() {
        let runs = [
            run("7b Routing number", x: 0.09, y: 0.38), run("990000017", x: 0.24, y: 0.38, width: 0.1),
            run("7c Account number", x: 0.44, y: 0.38, width: 0.13), run("004455667788", x: 0.58, y: 0.38, width: 0.14),
            run("Driver's License Number (voluntary)", x: 0.32, y: 0.67), run("S123 456 789 012", x: 0.32, y: 0.65)
        ]
        XCTAssertEqual(values(runs, .routing), ["990000017"])
        XCTAssertTrue(values(runs, .account).contains("004455667788"))
        XCTAssertEqual(values(runs, .license), ["S123456789012"])
    }

    @MainActor func testLabelEdgeCasesAndColumnIsolation() {
        // Label directly below value (fill-in line layout).
        let below = [run("987654320", x: 0.1, y: 0.80), run("Social Security Number", x: 0.1, y: 0.78)]
        XCTAssertEqual(values(below, .ssn), ["987654320"])
        // Two-column bleed must not match an unrelated prefixed number.
        let twoCol = [run("Your SSN", x: 0.05, y: 0.8, width: 0.1), run("Lot 313370000", x: 0.50, y: 0.8, width: 0.15)]
        XCTAssertEqual(values(twoCol, .ssn), [])
        // Multi-letter/lowercase accounts, ISO & written DOBs, 4-digit PINs, CSV SSN.
        let extras = [
            run("Account number", x: 0.1, y: 0.9), run("AB12345678", x: 0.1, y: 0.88),
            run("Date of birth", x: 0.1, y: 0.8), run("1979-03-14", x: 0.1, y: 0.78),
            run("DOB", x: 0.4, y: 0.8), run("March 14, 1979", x: 0.4, y: 0.78),
            run("PIN", x: 0.1, y: 0.7), run("4829", x: 0.1, y: 0.68),
            run("SSN: 987654320,19790314", x: 0.1, y: 0.6, width: 0.35)
        ]
        XCTAssertEqual(values(extras, .account), ["AB12345678"])
        XCTAssertEqual(values(extras, .birthDate).count, 2)
        XCTAssertEqual(values(extras, .pin), ["4829"])
        XCTAssertEqual(values(extras, .ssn), ["987654320"])
    }

    // MARK: - Split digits

    @MainActor func testDigitBoxesAreJoined() {
        let boxes = "987654320".enumerated().map { run(String($1), x: 0.1 + CGFloat($0) * 0.023, y: 0.8, width: 0.01) }
        let joined = TextRun.joiningSplitDigits(boxes)
        XCTAssertEqual(joined.map(\.text), ["9 8 7 6 5 4 3 2 0"])
        var tracer = IdentifierTracer()
        let rects = RunScanner.rects(in: boxes, tracer: &tracer)
        XCTAssertEqual(tracer.values, ["987654320"])
        XCTAssertTrue(rects.contains { $0.minX <= 0.101 && $0.maxX >= 0.293 })
    }

    // MARK: - Tracing

    @MainActor func testTracerFindsOtherFormatsAndMisreads() {
        var tracer = IdentifierTracer()
        tracer.confirm("987-65-4320")
        for text in ["987654320", "987 65 4320", "987-65-4320", "9 8 7 6 5 4 3 2 0", "id/987654320/2099", "987654328"] {
            XCTAssertFalse(tracer.rects(in: [run(text, x: 0.1, y: 0.1)]).isEmpty, text)
        }
        for text in ["313370000", "9,876.54", "987654"] {
            XCTAssertTrue(tracer.rects(in: [run(text, x: 0.1, y: 0.1)]).isEmpty, text)
        }
    }

    @MainActor func testTracerIgnoresShortValues() {
        var tracer = IdentifierTracer()
        tracer.confirm("48291")
        XCTAssertTrue(tracer.values.isEmpty)
        // Low-confidence model guesses are not confirmed, while high-confidence IBANs are.
        tracer.confirm(DetectedSpan(category: "account_number", text: "313370000", start: 0, end: 9, confidence: 0.5))
        XCTAssertTrue(tracer.values.isEmpty)
        tracer.confirm(DetectedSpan(category: "account_number", text: "PL61 1090 1014 0000 0712 1981 2874", start: 0, end: 34, confidence: 0.99))
        XCTAssertEqual(tracer.values, ["PL61109010140000071219812874"])
        // OCR letter confusion is traced for confirmed 9-digit IDs, without matching inside longer numbers.
        tracer.confirm("987654320")
        XCTAssertFalse(tracer.rects(in: [run("98765432O", x: 0.1, y: 0.1)]).isEmpty)
        XCTAssertTrue(tracer.rects(in: [run("1119876543209999", x: 0.1, y: 0.1)]).isEmpty)
    }

    // MARK: - Names

    @MainActor func testNamesAreLearnedAndTraced() {
        let runs = [
            run("Name(s) shown on form", x: 0.05, y: 0.9), run("Jordan Q Testerly & Casey R Testerly", x: 0.05, y: 0.88, width: 0.3),
            run("Home Address", x: 0.05, y: 0.86), run("Enter your address and savings account type", x: 0.05, y: 0.5),
            run("jordan.testerly@example.com", x: 0.05, y: 0.4)
        ]
        var names = NameFinder(documentRuns: runs)
        XCTAssertEqual(names.captionedRects(in: runs).count, 1)
        func hidden(_ text: String) -> [String] { names.namedRanges(in: text).map { String(Array(text)[$0]) } }
        XCTAssertEqual(hidden("Testerly Jordan Q & Casey R"), ["Testerly Jordan Q & Casey R"])
        XCTAssertEqual(hidden("1 Robin Testerly Child"), ["Robin Testerly"])
        XCTAssertEqual(hidden("TESTERLY"), ["TESTERLY"])
        XCTAssertEqual(hidden("Enter your address and savings account type"), [])
        XCTAssertEqual(hidden("New Mexico State Department"), [])
    }

    @MainActor func testNamesThatAreAlsoWordsNeedAFullName() {
        var names = NameFinder(documentRuns: [run("you will be asked", x: 0, y: 0)])
        names.confirm("Will Testerly")
        XCTAssertEqual(names.namedRanges(in: "Will you attend?"), [])
        XCTAssertEqual(names.namedRanges(in: "Will Testerly attended").count, 1)
    }

    @MainActor func testFormWordsAreNotLearnedAsNames() {
        var names = NameFinder(documentRuns: [run("total savings", x: 0, y: 0)])
        names.confirm("Personal Savings")
        names.confirm("New Mexico")
        XCTAssertEqual(names.namedRanges(in: "Personal Savings Bank"), [])
        XCTAssertEqual(names.namedRanges(in: "New Mexico City"), [])
    }

    @MainActor func testNameFinderUnicodePunctuationAndAllCapsEdgeCases() {
        func hidden(_ finder: NameFinder, _ text: String) -> [String] {
            finder.namedRanges(in: text).map { String(Array(text)[$0]) }
        }
        // Middle initial with period.
        var dotted = NameFinder(documentRuns: [])
        dotted.confirm("Jordan Q. Testerly")
        XCTAssertEqual(hidden(dotted, "Jordan Q. Testerly"), ["Jordan Q. Testerly"])
        XCTAssertEqual(hidden(dotted, "Robin A. Testerly"), ["Robin A. Testerly"])

        // Accented / non-English names.
        let accentedRuns = [run("First name and last name", x: 0.05, y: 0.9), run("José García", x: 0.05, y: 0.88)]
        var accented = NameFinder(documentRuns: accentedRuns)
        XCTAssertEqual(accented.captionedRects(in: accentedRuns).count, 1)
        accented.confirm("Łukasz Dąbrowski")
        accented.confirm("Renée Müller")
        XCTAssertEqual(hidden(accented, "José García"), ["José García"])
        XCTAssertEqual(hidden(accented, "Łukasz Dąbrowski"), ["Łukasz Dąbrowski"])
        XCTAssertEqual(hidden(accented, "Renée Müller"), ["Renée Müller"])

        // Comma before suffix must not make the first name the surname.
        var suffixed = NameFinder(documentRuns: [])
        suffixed.confirm("John Smith, Jr.")
        XCTAssertEqual(hidden(suffixed, "Jane Smith"), ["Jane Smith"])
        XCTAssertEqual(hidden(suffixed, "John Street"), [])

        // Common-word names under captions and same-run "Caption: Value".
        let captionedRuns = [
            run("you will be asked", x: 0.05, y: 0.5),
            run("First name and last name", x: 0.05, y: 0.9), run("Will Testerly", x: 0.05, y: 0.88),
            run("Spouse's first name", x: 0.05, y: 0.8), run("Virginia Smith", x: 0.05, y: 0.78),
            run("Dependent's name", x: 0.05, y: 0.7), run("Jordan Washington", x: 0.05, y: 0.68),
            run("Full Name: Casey Fakename", x: 0.05, y: 0.6),
            run("Home Address: 1200 Example Ave", x: 0.05, y: 0.55)
        ]
        var captioned = NameFinder(documentRuns: captionedRuns)
        XCTAssertEqual(captioned.captionedRects(in: captionedRuns).count, 5)
        XCTAssertEqual(hidden(captioned, "Jordan Washington attended"), ["Jordan Washington"])
        XCTAssertEqual(hidden(captioned, "Washington State Department"), [])

        // ALL-CAPS org labels must not spread across headings.
        let capsRuns = [run("PATIENT NAME", x: 0.05, y: 0.9), run("ACME MEDICAL", x: 0.05, y: 0.88)]
        var caps = NameFinder(documentRuns: capsRuns)
        XCTAssertEqual(caps.captionedRects(in: capsRuns).count, 0)
        XCTAssertEqual(hidden(caps, "GENERAL MEDICAL SUMMARY"), [])
    }

    // MARK: - Chunking

    func testChunksCoverEverythingAndOverlap() {
        let text = (0..<900).map { "word\($0)" + ($0 % 9 == 0 ? "\n" : " ") }.joined()
        let characters = Array(text)
        let chunks = TextChunker.chunks(text)
        XCTAssertGreaterThan(chunks.count, 3)
        XCTAssertEqual(chunks.first?.offset, 0)
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            XCTAssertGreaterThanOrEqual(previous.offset + previous.text.count - next.offset, 100)
            XCTAssertGreaterThan(next.offset, previous.offset)
        }
        for chunk in chunks { XCTAssertEqual(String(characters[chunk.offset..<(chunk.offset + chunk.text.count)]), chunk.text) }
        XCTAssertEqual(chunks.last.map { $0.offset + $0.text.count }, characters.count)
    }

    func testChunkEdgeCases() {
        XCTAssertEqual(TextChunker.chunks(""), [])
        XCTAssertEqual(TextChunker.chunks("short"), [.init(text: "short", offset: 0)])
        XCTAssertEqual(TextChunker.chunks(String(repeating: "9", count: 4000)).last.map { $0.offset + $0.text.count }, 4000)
    }

    // MARK: - Page geometry

    @MainActor func testPageFrameRoundTrips() {
        let rect = CGRect(x: 90, y: 160, width: 70, height: 12)
        for rotation in [0, 90, 180, 270, -90] {
            let frame = PageFrame(bounds: CGRect(x: 50, y: 100, width: 500, height: 600), rotation: rotation)
            let back = frame.pageRect(fromDisplay: frame.displayRect(fromPage: rect))
            XCTAssertEqual(back.minX, rect.minX, accuracy: 0.001)
            XCTAssertEqual(back.minY, rect.minY, accuracy: 0.001)
            XCTAssertEqual(back.width, rect.width, accuracy: 0.001)
            XCTAssertEqual(back.height, rect.height, accuracy: 0.001)
        }
        // Rotated 90° clockwise, the bottom-left corner of the page is displayed at the top left.
        let turned = PageFrame(bounds: CGRect(x: 0, y: 0, width: 600, height: 800), rotation: 90)
        let corner = turned.displayRect(fromPage: CGRect(x: 0, y: 0, width: 6, height: 8))
        XCTAssertEqual(corner.minX, 0, accuracy: 0.001)
        XCTAssertEqual(corner.maxY, 1, accuracy: 0.001)
    }

    @MainActor func testNarrowPageTextReaderAndCroppedExport() throws {
        // Tall/narrow page (receipt proportions): words on one line must stay grouped.
        let narrowData = makeSinglePagePDF(mediaBox: CGRect(x: 0, y: 0, width: 226, height: 1000)) { ctx in
            draw("Social security number", at: CGPoint(x: 10, y: 900), size: 10, in: ctx)
            draw("987654320", at: CGPoint(x: 10, y: 884), size: 10, in: ctx)
        }
        let narrowDoc = try XCTUnwrap(PDFDocument(data: narrowData))
        let narrowPage = try XCTUnwrap(narrowDoc.page(at: 0))
        let (runs, _) = NativeTextReader.read(narrowPage, frame: PageFrame(narrowPage))
        XCTAssertEqual(values(runs, .ssn), ["987654320"])

        // Cropped PDF: content outside cropBox must stay hidden after rasterized export, and rotation must survive.
        let croppedData = makeSinglePagePDF(
            mediaBox: CGRect(x: 0, y: 0, width: 400, height: 500),
            cropBox: CGRect(x: 50, y: 50, width: 300, height: 400),
            rotation: 90
        ) { ctx in
            draw("SECRET-OUTSIDE-CROP", at: CGPoint(x: 60, y: 20), size: 12, in: ctx)
            draw("VISIBLE-INSIDE", at: CGPoint(x: 100, y: 250), size: 12, in: ctx)
        }
        let redactor = PDFRedactor()
        XCTAssertTrue(redactor.loadPDF(data: croppedData, originalURL: URL(fileURLWithPath: "/cropped.pdf")))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cropped-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: out) }
        XCTAssertNotNil(redactor.saveSecurely(to: out, options: ExportOptions(removeMetadata: true)))
        let exported = try XCTUnwrap(PDFDocument(url: out))
        let exportedPage = try XCTUnwrap(exported.page(at: 0))
        XCTAssertEqual(exportedPage.rotation, 90)
        XCTAssertEqual(exportedPage.bounds(for: .mediaBox).size.width, 300, accuracy: 1)
        XCTAssertEqual(exportedPage.bounds(for: .mediaBox).size.height, 400, accuracy: 1)
        XCTAssertTrue((exportedPage.string ?? "").isEmpty)
    }

    @MainActor func testHasInkDetectsFaintText() throws {
        let faintData = makeSinglePagePDF(mediaBox: CGRect(x: 0, y: 0, width: 612, height: 792)) { ctx in
            draw("987-65-4320", at: CGPoint(x: 72, y: 700), size: 10, color: NSColor(white: 0.65, alpha: 1), in: ctx)
        }
        let faintPage = try XCTUnwrap(PDFDocument(data: faintData)?.page(at: 0))
        let faintImage = try XCTUnwrap(RedactionTests.render(faintPage))
        XCTAssertTrue(OCREngine.hasInk(faintImage))

        let blankData = makeSinglePagePDF(mediaBox: CGRect(x: 0, y: 0, width: 612, height: 792)) { _ in }
        let blankPage = try XCTUnwrap(PDFDocument(data: blankData)?.page(at: 0))
        let blankImage = try XCTUnwrap(RedactionTests.render(blankPage))
        XCTAssertFalse(OCREngine.hasInk(blankImage))
    }

    @MainActor private func makeSinglePagePDF(
        mediaBox: CGRect, cropBox: CGRect? = nil, rotation: Int = 0, drawBody: (CGContext) -> Void
    ) -> Data {
        let data = NSMutableData()
        var mb = mediaBox
        let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &mb, nil)!
        var pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &mb, count: MemoryLayout<CGRect>.size)]
        if var cb = cropBox { pageInfo[kCGPDFContextCropBox] = Data(bytes: &cb, count: MemoryLayout<CGRect>.size) }
        ctx.beginPDFPage(pageInfo as CFDictionary)
        drawBody(ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        guard rotation != 0, let doc = PDFDocument(data: data as Data), let page = doc.page(at: 0) else { return data as Data }
        page.rotation = rotation
        return doc.dataRepresentation() ?? (data as Data)
    }

    @MainActor private func draw(_ text: String, at point: CGPoint, size: CGFloat, color: NSColor = .black, in ctx: CGContext) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }

    /// The rules alone, with no model and no OCR, must find every ID in the text layer.
    @MainActor func testRulesFindEveryIDInTextLayer() throws {
        let idKinds: Set<String> = ["ssn", "ein", "routing", "account", "ptin", "license", "phone", "pin", "dob", "zip", "name", "address"]
        for document in DummyDocument.all where document.name.hasSuffix("-text") {
            let doc = try XCTUnwrap(PDFDocument(data: document.data))
            for index in 0..<doc.pageCount {
                let page = try XCTUnwrap(doc.page(at: index))
                let (runs, frame) = NativeTextReader.read(page, frame: PageFrame(page))
                var tracer = IdentifierTracer()
                var rects = RunScanner.rects(in: runs, tracer: &tracer)
                var names = NameFinder(documentRuns: runs)
                rects += names.captionedRects(in: runs) + names.tracedRects(in: runs)
                for run in runs { rects += PatternMatcher.detect(run.text).map { run.rect(for: $0.start..<$0.end) } }
                let found = rects.map { frame.pageRect(fromDisplay: $0).insetBy(dx: -2, dy: -3) }
                for item in document.items where item.page == index {
                    let covered = found.contains { $0.contains(item.rect) }
                    if item.hide, idKinds.contains(item.kind) { XCTAssertTrue(covered, "\(document.name) p\(index + 1) missed \(item.kind) \(item.text)") }
                    if !item.hide { XCTAssertFalse(covered, "\(document.name) p\(index + 1) hid \(item.kind) \(item.text)") }
                }
            }
        }
    }
}
