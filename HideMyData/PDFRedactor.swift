import Foundation
import PDFKit
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
internal import UniformTypeIdentifiers

enum RedactionStyle: String, CaseIterable, Identifiable {
    case blackRectangle
    case blur

    var id: Self { self }

    var displayName: String {
        switch self {
        case .blackRectangle: return "Black"
        case .blur: return "Blur"
        }
    }
}

enum EditingMode: String, CaseIterable, Identifiable {
    case view
    case add
    case remove

    var id: Self { self }

    var displayName: String {
        switch self {
        case .view: return "View"
        case .add: return "Add"
        case .remove: return "Remove"
        }
    }

    var systemImage: String {
        switch self {
        case .view: return "eye"
        case .add: return "plus.square"
        case .remove: return "minus.square"
        }
    }
}

@Observable
@MainActor
final class PDFRedactor {
    enum Phase: Equatable {
        case empty
        case loaded
        case detecting
        case redacted(spanCount: Int, rectCount: Int)
        case saved(URL)
        case failed(String)
    }

    var phase: Phase = .empty
    var document: PDFDocument?
    var sourceURL: URL?
    var editingMode: EditingMode = .view
    var redactionStyle: RedactionStyle = .blackRectangle {
        didSet { if oldValue != redactionStyle { restyleAllAnnotations() } }
    }

    /// Pages (from 1) that detection could not read in full. They need checking by eye before export.
    private(set) var unreadablePages: [Int] = []
    /// Whether the user closed the warning about `unreadablePages`. Export still asks.
    var isWarningDismissed = false
    /// What detection is doing right now.
    private(set) var progress: String?
    /// How much of the document is done, from 0 to 1. Nil while that is not known.
    private(set) var progressFraction: Double?

    /// A request to scroll the viewer to a page. Each request is new, so asking for the same page twice works.
    struct PageJump: Equatable {
        let id = UUID()
        let index: Int
    }
    private(set) var pageJump: PageJump?

    /// Scrolls the viewer to a page, counted from 1.
    func show(page number: Int) {
        pageJump = PageJump(index: number - 1)
    }

    private var redactionAnnotations: [(page: PDFPage, annotation: PDFAnnotation)] = []
    private let blurCache: NSCache<PDFPage, CGImage> = {
        let cache = NSCache<PDFPage, CGImage>()
        cache.countLimit = 8
        return cache
    }()
    private var detectionTask: Task<Void, Never>?
    private var detectionGeneration = 0
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    var statusText: String {
        switch phase {
        case .empty: return "No document"
        case .loaded:
            if redactionAnnotations.isEmpty { return "Loaded" }
            return "\(redactionAnnotations.count) rectangle\(redactionAnnotations.count == 1 ? "" : "s")"
        case .detecting: return "Detecting PII…"
        case .redacted(_, let r):
            return "\(r) redaction\(r == 1 ? "" : "s")"
        case .saved(let url): return "Saved → \(url.lastPathComponent)"
        case .failed(let m): return "Failed: \(m)"
        }
    }

    var hasRedactions: Bool { !redactionAnnotations.isEmpty }
    var canDetect: Bool { document != nil && phase != .detecting }
    var redactionCount: Int { redactionAnnotations.count }

    var unreadableWarning: String? {
        guard !unreadablePages.isEmpty else { return nil }
        let list = unreadablePages.map(String.init).formatted(.list(type: .and))
        return unreadablePages.count == 1 ? "Page \(list) couldn't be read in full" : "Pages \(list) couldn't be read in full"
    }

    // MARK: - Open / Save

    @discardableResult
    func openPDF() -> Bool {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return loadPDF(from: url)
    }

    @discardableResult
    func loadPDF(from url: URL) -> Bool {
        guard let doc = PDFDocument(url: url) else {
            phase = .failed("Could not open PDF at \(url.lastPathComponent)")
            return false
        }
        cancelDetection()
        clearRedactions(silently: true)
        blurCache.removeAllObjects()
        self.document = doc
        self.pageJump = nil
        self.sourceURL = url
        self.phase = .loaded
        return true
    }

    /// Load a PDF whose bytes are already in memory. Used by the recents flow so the
    /// security-scoped resource can be released as soon as the file is read, while
    /// `sourceURL` still points at the original location for save-name suggestions.
    @discardableResult
    func loadPDF(data: Data, originalURL: URL) -> Bool {
        guard let doc = PDFDocument(data: data) else {
            phase = .failed("Could not open PDF at \(originalURL.lastPathComponent)")
            return false
        }
        cancelDetection()
        clearRedactions(silently: true)
        blurCache.removeAllObjects()
        self.document = doc
        self.pageJump = nil
        self.sourceURL = originalURL
        self.phase = .loaded
        return true
    }

    func save() {
        guard document != nil, phase != .detecting else { return }
        if let warning = unreadableWarning, !ExportWarning.confirm(warning) { return }
        let panel = NSSavePanel()
        let exportAccessory = ExportOptionsAccessoryView()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = suggestedSaveName()
        panel.accessoryView = exportAccessory
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if let outURL = saveSecurely(to: url, options: exportAccessory.options) {
            phase = .saved(outURL)
        } else {
            phase = .failed("Could not write redacted PDF")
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
        endProgress()
        detectionTask?.cancel()
        detectionTask = nil
    }

    private func endProgress() {
        progress = nil
        progressFraction = nil
    }

    private func isCurrentRun(_ runID: Int) -> Bool {
        !Task.isCancelled && detectionGeneration == runID
    }

    func runDetection(using detector: PIIDetector) async {
        guard let doc = document else { return }
        detectionGeneration += 1
        let runID = detectionGeneration
        clearRedactions(silently: true)
        phase = .detecting
        defer { if detectionGeneration == runID { endProgress() } }
        if !OCREngine.isPrepared {
            progress = "Getting text recognition ready. This can take a minute or two after an update…"
            await OCREngine.prepare()
        }

        var tracer = IdentifierTracer()
        var readings: [PageReading] = []
        var people: [String] = []

        // OCR and the model use different hardware, so the next page is read while this one is checked.
        var nextReading: Task<PageReading, Never>?
        defer { nextReading?.cancel() }

        for pageIndex in 0..<doc.pageCount {
            guard isCurrentRun(runID) else { return }
            progress = "Checking page \(pageIndex + 1) of \(doc.pageCount)…"
            progressFraction = Double(pageIndex) / Double(doc.pageCount)
            guard let page = doc.page(at: pageIndex) else {
                unreadablePages.append(pageIndex + 1)
                nextReading = nil
                continue
            }
            let reading: PageReading
            if let started = nextReading { reading = await started.value } else { reading = await read(page) }
            guard isCurrentRun(runID) else { return }
            nextReading = doc.page(at: pageIndex + 1).map { next in Task { await read(next) } }
            if !reading.isComplete { unreadablePages.append(pageIndex + 1) }
            readings.append(reading)

            do {
                people += try await redactSpans(in: reading, using: detector, tracer: &tracer, runID: runID)
            } catch is CancellationError {
                return
            } catch {
                guard isCurrentRun(runID) else { return }
                unreadablePages = Array(1...doc.pageCount)
                phase = .failed("Inference error on page \(pageIndex + 1): \(error.localizedDescription)")
                return
            }
            guard isCurrentRun(runID) else { return }
            for source in reading.sources {
                addDetected(RunScanner.rects(in: source.runs, tracer: &tracer), in: source.frame, on: reading.page)
            }
        }

        guard isCurrentRun(runID) else { return }
        // With the whole document read, hide captioned names, then every other copy of each confirmed ID and name.
        var names = NameFinder(documentRuns: readings.flatMap { $0.sources.flatMap(\.runs) })
        people.forEach { names.confirm($0) }
        for reading in readings {
            for (runs, frame) in reading.sources {
                addDetected(names.captionedRects(in: runs), in: frame, on: reading.page)
            }
        }
        for reading in readings {
            for (runs, frame) in reading.sources {
                let copies = tracer.rects(in: runs + TextRun.joiningSplitDigits(runs)) + names.tracedRects(in: runs)
                addDetected(copies, in: frame, on: reading.page)
            }
        }

        phase = .redacted(spanCount: redactionAnnotations.count, rectCount: redactionAnnotations.count)
    }

    /// Everything that could be read from one page: its text layer, plus OCR at two sizes
    /// and in bands, because each pass picks up some values the others miss.
    private struct PageReading {
        let page: PDFPage
        let nativeText: String
        let native: (runs: [TextRun], frame: PageFrame)
        let ocr: [(page: OCRPage, frame: PageFrame)]
        let sources: [(runs: [TextRun], frame: PageFrame)]
        let isComplete: Bool

        var hasNativeText: Bool { !nativeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func read(_ page: PDFPage) async -> PageReading {
        var frame = PageFrame(page)
        var ocr: [(page: OCRPage, frame: PageFrame)] = []
        var failed = false
        var hasInk = false
        // The first pass shows which way up the text is. The larger pass and the bands then run side by side.
        if let image = renderUnrotated(page, scale: 2), let displayed = frame.upright(image) {
            hasInk = OCREngine.hasInk(displayed)
            if let result = try? await OCREngine.recognize(displayed) {
                ocr.append((result, frame))
                let readable = frame.uprighted(for: result.directions(imageSize: CGSize(width: displayed.width, height: displayed.height)))
                if readable.rotation != frame.rotation {
                    if let turned = readable.upright(image), let better = try? await OCREngine.recognize(turned) {
                        frame = readable
                        ocr.append((better, frame))
                    } else {
                        failed = true
                    }
                }
            } else {
                failed = true
            }
        } else {
            failed = true
        }
        if !Task.isCancelled, let image = renderUnrotated(page, scale: 3), let displayed = frame.upright(image) {
            hasInk = hasInk || OCREngine.hasInk(displayed)
            async let whole = try? OCREngine.recognize(displayed)
            async let bands = try? OCREngine.recognizeBands(displayed)
            if let whole = await whole { ocr.append((whole, frame)) } else { failed = true }
            if let bands = await bands { ocr += bands.map { ($0, frame) } } else { failed = true }
        } else {
            failed = true
        }
        let native = NativeTextReader.read(page, frame: PageFrame(page))
        let foundNothing = hasInk && ocr.allSatisfy(\.page.combinedText.isEmpty)
        return PageReading(
            page: page,
            nativeText: page.string ?? "",
            native: native,
            ocr: ocr,
            sources: [native] + ocr.map { ($0.page.runs, $0.frame) },
            isComplete: !failed && !foundNothing
        )
    }

    /// Runs the model and the text patterns over the page's text, then over any OCR text not already covered.
    /// Returns the names of people the model was confident about.
    private func redactSpans(
        in reading: PageReading, using detector: PIIDetector, tracer: inout IdentifierTracer, runID: Int
    ) async throws -> [String] {
        var covered: [(text: String, rect: CGRect)] = []
        var people: [String] = []
        if reading.hasNativeText {
            covered = reading.native.runs.map { ($0.text, reading.native.frame.pageRect(fromDisplay: $0.box)) }
            for span in try await spans(in: reading.nativeText, using: detector, runID: runID) {
                tracer.confirm(span)
                if span.isConfidentName { people.append(span.text) }
                let rects = nativeRects(for: span, in: reading)
                if rects.isEmpty {
                    for source in reading.ocr {
                        addDetected(ocrRects(matching: span.text, in: source.page), in: source.frame, on: reading.page)
                    }
                } else {
                    for rect in rects { addDetected(pageRect: rect, on: reading.page) }
                }
            }
        }
        for (ocrPage, frame) in reading.ocr {
            let fresh = ocrPage.lines(notCoveredBy: covered) { frame.pageRect(fromDisplay: $0) }
            guard !fresh.combinedText.isEmpty else { continue }
            covered += fresh.runs.map { ($0.text, frame.pageRect(fromDisplay: $0.box)) }
            let input = OCRNormalizer.normalize(fresh.combinedText)
            for span in try await spans(in: input.text, using: detector, runID: runID) {
                tracer.confirm(span)
                if span.isConfidentName { people.append(span.text) }
                let range = OCRNormalizer.translateRange(
                    start: span.start, end: span.end, map: input.offsetMap, originalCount: fresh.combinedText.count
                )
                addDetected(fresh.normalizedBoxes(start: range.start, end: range.end).map(OCRPage.padded), in: frame, on: reading.page)
            }
        }
        return people
    }

    private func spans(in text: String, using detector: PIIDetector, runID: Int) async throws -> [DetectedSpan] {
        guard isCurrentRun(runID) else { throw CancellationError() }
        let result = await detector.detect(text)
        guard isCurrentRun(runID) else { throw CancellationError() }
        return try result.get()
    }

    /// Draws the page as if it had no rotation, without our own redaction boxes, so pixels map directly to page coordinates.
    private func renderUnrotated(_ page: PDFPage, scale: CGFloat) -> CGImage? {
        let pageBounds = page.bounds(for: .cropBox)
        let maxDimension: CGFloat = 4096
        let effectiveScale = min(scale, maxDimension / max(pageBounds.width, pageBounds.height, 1))
        let pixelWidth = Int(pageBounds.width * effectiveScale)
        let pixelHeight = Int(pageBounds.height * effectiveScale)
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let detached = redactionAnnotations.filter { $0.page === page }.map { $0.annotation }
        for ann in detached { page.removeAnnotation(ann) }
        let rotation = page.rotation
        if rotation != 0 { page.rotation = 0 }
        defer {
            if rotation != 0 { page.rotation = rotation }
            for ann in detached { page.addAnnotation(ann) }
        }

        guard let ctx = CGContext(
            data: nil, width: pixelWidth, height: pixelHeight,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.scaleBy(x: effectiveScale, y: effectiveScale)
        page.draw(with: .cropBox, to: ctx)
        return ctx.makeImage()
    }

    // MARK: - Annotations

    enum RedactionSource { case auto, manual }

    private func addDetected(_ displayRects: [CGRect], in frame: PageFrame, on page: PDFPage) {
        for rect in displayRects { addDetected(pageRect: frame.pageRect(fromDisplay: rect), on: page) }
    }

    /// The same value is usually found several ways, so skip boxes that are already covered.
    private func addDetected(pageRect rect: CGRect, on page: PDFPage) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let isCovered = redactionAnnotations.contains { $0.page === page && $0.annotation.bounds.insetBy(dx: -0.5, dy: -0.5).contains(rect) }
        if !isCovered { addRedaction(rect: rect, on: page, source: .auto) }
    }

    @discardableResult
    func addRedaction(rect: CGRect, on page: PDFPage, source: RedactionSource = .manual) -> PDFAnnotation {
        let padded = rect.insetBy(dx: -1, dy: -1)
        let ann: PDFAnnotation
        switch redactionStyle {
        case .blackRectangle:
            let blackAnn = BlackRedactionAnnotation(bounds: padded, forType: .square, withProperties: nil)
            blackAnn.border = nil
            ann = blackAnn
        case .blur:
            let blurAnn = BlurRedactionAnnotation(bounds: padded, forType: .square, withProperties: nil)
            blurAnn.border = nil
            blurAnn.blurredPageImage = blurredImage(for: page)
            blurAnn.pageMediaBoxRect = page.bounds(for: .cropBox)
            ann = blurAnn
        }
        page.addAnnotation(ann)
        redactionAnnotations.append((page, ann))

        let count = redactionAnnotations.count
        switch phase {
        case .loaded, .saved:
            if source == .manual { phase = .redacted(spanCount: 0, rectCount: count) }
        case .redacted:
            phase = .redacted(spanCount: 0, rectCount: count)
        default:
            break
        }
        return ann
    }

    func removeRedaction(_ ann: PDFAnnotation, on page: PDFPage) {
        page.removeAnnotation(ann)
        redactionAnnotations.removeAll { $0.annotation === ann }
        if redactionAnnotations.isEmpty, document != nil {
            phase = .loaded
        } else if case .redacted = phase {
            phase = .redacted(spanCount: 0, rectCount: redactionAnnotations.count)
        }
    }

    func isRedaction(_ ann: PDFAnnotation) -> Bool {
        redactionAnnotations.contains { $0.annotation === ann }
    }

    func clearRedactions() {
        cancelDetection()
        clearRedactions(silently: false)
    }

    private func clearRedactions(silently: Bool) {
        for (page, ann) in redactionAnnotations {
            page.removeAnnotation(ann)
        }
        redactionAnnotations.removeAll()
        unreadablePages.removeAll()
        isWarningDismissed = false
        if !silently, document != nil { phase = .loaded }
    }

    private func restyleAllAnnotations() {
        let priorPhase = phase
        let snapshot = redactionAnnotations
        redactionAnnotations.removeAll()
        for (page, ann) in snapshot {
            let bounds = ann.bounds.insetBy(dx: 1, dy: 1)
            page.removeAnnotation(ann)
            addRedaction(rect: bounds, on: page, source: .auto)
        }
        phase = priorPhase
    }

    // MARK: - Bounding rects via character offsets (with text-search fallback)

    private func nativeRects(for span: DetectedSpan, in reading: PageReading) -> [CGRect] {
        if span.start >= 0,
           span.end > span.start,
           let utf16Range = nsRange(start: span.start, end: span.end, in: reading.nativeText),
           let selection = reading.page.selection(for: utf16Range) {
            let rects = perLineRects(of: selection, on: reading.page)
            if !rects.isEmpty { return rects }
        }
        return rectsByTextSearch(needle: span.text, on: reading.page)
    }

    private func nsRange(start: Int, end: Int, in text: String) -> NSRange? {
        guard start <= text.count, end <= text.count, start <= end else { return nil }
        let s = text.index(text.startIndex, offsetBy: start)
        let e = text.index(text.startIndex, offsetBy: end)
        let utf16Start = text.utf16.distance(from: text.utf16.startIndex, to: s.samePosition(in: text.utf16) ?? text.utf16.startIndex)
        let utf16End = text.utf16.distance(from: text.utf16.startIndex, to: e.samePosition(in: text.utf16) ?? text.utf16.startIndex)
        return NSRange(location: utf16Start, length: utf16End - utf16Start)
    }

    private func perLineRects(of selection: PDFSelection, on page: PDFPage) -> [CGRect] {
        var rects: [CGRect] = []
        for line in selection.selectionsByLine() {
            for selPage in line.pages where selPage === page {
                let bounds = line.bounds(for: selPage)
                if bounds.width > 0.5 && bounds.height > 0.5 {
                    rects.append(bounds)
                }
            }
        }
        return rects
    }

    private func rectsByTextSearch(needle: String, on page: PDFPage) -> [CGRect] {
        guard let doc = page.document, !needle.isEmpty else { return [] }
        let selections = doc.findString(needle, withOptions: [.caseInsensitive])
        var rects: [CGRect] = []
        for selection in selections {
            rects.append(contentsOf: perLineRects(of: selection, on: page))
        }
        return rects
    }

    /// Display rects of every place the OCR text contains `needle`.
    private func ocrRects(matching needle: String, in ocrPage: OCRPage) -> [CGRect] {
        guard !needle.isEmpty else { return [] }
        let text = ocrPage.combinedText
        var results: [CGRect] = []
        var searchStart = text.startIndex
        while let r = text.range(of: needle, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            let s = text.distance(from: text.startIndex, to: r.lowerBound)
            let e = text.distance(from: text.startIndex, to: r.upperBound)
            results.append(contentsOf: ocrPage.normalizedBoxes(start: s, end: e).map(OCRPage.padded))
            searchStart = r.upperBound
        }
        return results
    }

    // MARK: - Blurred page snapshot (for editor preview)

    private func blurredImage(for page: PDFPage) -> CGImage? {
        if let cached = blurCache.object(forKey: page) { return cached }

        guard let sharpCG = renderUnrotated(page, scale: 2) else { return nil }
        guard let blurred = gaussianBlurred(sharpCG) else { return nil }

        blurCache.setObject(blurred, forKey: page)
        return blurred
    }

    private func gaussianBlurred(_ sharp: CGImage) -> CGImage? {
        let sharpCI = CIImage(cgImage: sharp)
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = sharpCI
        blur.radius = Float(min(sharp.width, sharp.height)) * 0.02
        guard let blurredCI = blur.outputImage?.cropped(to: sharpCI.extent) else { return nil }
        return Self.ciContext.createCGImage(blurredCI, from: blurredCI.extent)
    }

    // MARK: - True (rasterized) save

    func saveSecurely(to url: URL, options: ExportOptions) -> URL? {
        guard let doc = document else { return nil }
        let newDoc = PDFDocument()
        newDoc.documentAttributes = options.removeMetadata ? [:] : doc.documentAttributes

        for pageIndex in 0..<doc.pageCount {
            guard let page = doc.page(at: pageIndex) else { continue }
            let rectsForPage = redactionAnnotations
                .filter { $0.page === page }
                .map { $0.annotation.bounds }

            if rectsForPage.isEmpty && !options.removeMetadata {
                if let copy = page.copy() as? PDFPage {
                    newDoc.insert(copy, at: newDoc.pageCount)
                }
            } else {
                guard let baked = bakedPage(page, rects: rectsForPage, style: redactionStyle) else {
                    return nil
                }
                newDoc.insert(baked, at: newDoc.pageCount)
            }
        }

        return newDoc.write(to: url) ? url : nil
    }

    private func bakedPage(_ page: PDFPage, rects: [CGRect], style: RedactionStyle) -> PDFPage? {
        let pageBounds = page.bounds(for: .cropBox)
        let scale: CGFloat = 2.0
        guard let sharp = renderUnrotated(page, scale: scale) else { return nil }
        let pixelWidth = sharp.width
        let pixelHeight = sharp.height
        let scaleX = CGFloat(pixelWidth) / max(pageBounds.width, 1)
        let scaleY = CGFloat(pixelHeight) / max(pageBounds.height, 1)
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(sharp, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        let pixelRects: [CGRect] = rects.map { r in
            CGRect(x: (r.minX - pageBounds.minX) * scaleX, y: (r.minY - pageBounds.minY) * scaleY,
                   width: r.width * scaleX, height: r.height * scaleY)
                .insetBy(dx: -2, dy: -2)
        }

        switch style {
        case .blackRectangle:
            ctx.setFillColor(NSColor.black.cgColor)
            for r in pixelRects { ctx.fill(r) }

        case .blur:
            guard let blurredCG = gaussianBlurred(sharp) else { return nil }

            for r in pixelRects {
                ctx.saveGState()
                ctx.clip(to: r)
                ctx.draw(blurredCG, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
                ctx.restoreGState()
            }
        }

        guard let finalCG = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: finalCG, size: pageBounds.size)
        let baked = PDFPage(image: image)
        baked?.rotation = page.rotation
        return baked
    }

    private func suggestedSaveName() -> String {
        let base = sourceURL?.deletingPathExtension().lastPathComponent ?? "document"
        return "\(base)-redacted.pdf"
    }
}
