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
        detectionTask?.cancel()
        detectionTask = nil
    }

    private func isCurrentRun(_ runID: Int) -> Bool {
        !Task.isCancelled && detectionGeneration == runID
    }

    private func runDetection(using detector: PIIDetector) async {
        guard let doc = document else { return }
        detectionGeneration += 1
        let runID = detectionGeneration
        clearRedactions(silently: true)
        phase = .detecting

        var totalSpans = 0
        var totalRects = 0

        for pageIndex in 0..<doc.pageCount {
            guard isCurrentRun(runID) else { return }
            guard let page = doc.page(at: pageIndex) else {
                unreadablePages.append(pageIndex + 1)
                continue
            }

            let pageText = page.string ?? ""
            let source: PageTextSource
            let modelInput: String
            let offsetMap: [Int]
            if pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let ocrPage = await ocrText(for: page) else {
                    unreadablePages.append(pageIndex + 1)
                    continue
                }
                if ocrPage.combinedText.isEmpty {
                    if let image = renderUnrotated(page, scale: 1), OCREngine.hasInk(image) { unreadablePages.append(pageIndex + 1) }
                    continue
                }
                source = .ocr(ocrPage)
                let n = OCRNormalizer.normalize(ocrPage.combinedText)
                modelInput = n.text
                offsetMap = n.offsetMap
            } else {
                source = .nativeText(pageText)
                modelInput = pageText
                offsetMap = []
            }
            let result = await detector.detect(modelInput)
            guard isCurrentRun(runID) else { return }
            switch result {
            case .failure(let err):
                unreadablePages = Array(1...doc.pageCount)
                phase = .failed("Inference error on page \(pageIndex + 1): \(err.localizedDescription)")
                return
            case .success(let spans):
                totalSpans += spans.count
                var unmapped: [DetectedSpan] = []
                for span in spans {
                    let (s, e) = OCRNormalizer.translateRange(
                        start: span.start, end: span.end, map: offsetMap, originalCount: source.text.count
                    )
                    let translated = DetectedSpan(
                        category: span.category, text: span.text,
                        start: s, end: e, confidence: span.confidence
                    )
                    let rects = boundingRects(for: translated, source: source, on: page)
                    if rects.isEmpty {
                        unmapped.append(translated)
                    } else {
                        for rect in rects {
                            addRedaction(rect: rect, on: page, source: .auto)
                            totalRects += 1
                        }
                    }
                }
                if !unmapped.isEmpty, case .nativeText = source {
                    let recovered = await rectsViaOCRFallback(for: unmapped, on: page)
                    for (rect, _) in recovered {
                        addRedaction(rect: rect, on: page, source: .auto)
                        totalRects += 1
                    }
                }
            }
        }

        phase = .redacted(spanCount: totalSpans, rectCount: totalRects)
    }

    private enum PageTextSource {
        case nativeText(String)
        case ocr(OCRPage)

        var text: String {
            switch self {
            case .nativeText(let s): return s
            case .ocr(let p): return p.combinedText
            }
        }
    }

    private func ocrText(for page: PDFPage) async -> OCRPage? {
        guard let cg = renderUnrotated(page, scale: 2), let upright = PageFrame(page).upright(cg) else { return nil }
        return try? await OCREngine.recognize(upright)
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

    private func boundingRects(for span: DetectedSpan, source: PageTextSource, on page: PDFPage) -> [CGRect] {
        switch source {
        case .nativeText(let pageText):
            if span.start >= 0,
               span.end > span.start,
               let utf16Range = nsRange(start: span.start, end: span.end, in: pageText),
               let selection = page.selection(for: utf16Range) {
                let rects = perLineRects(of: selection, on: page)
                if !rects.isEmpty { return rects }
            }
            return rectsByTextSearch(needle: span.text, on: page)

        case .ocr(let ocrPage):
            let normRects = ocrPage.normalizedBoxes(start: span.start, end: span.end)
            let frame = PageFrame(page)
            return normRects.map(frame.pageRect(fromDisplay:))
        }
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

    private func rectsViaOCRFallback(for spans: [DetectedSpan], on page: PDFPage) async -> [(CGRect, DetectedSpan)] {
        guard let ocrPage = await ocrText(for: page), !ocrPage.combinedText.isEmpty else { return [] }
        let frame = PageFrame(page)
        let text = ocrPage.combinedText
        var results: [(CGRect, DetectedSpan)] = []
        for span in spans where !span.text.isEmpty {
            var searchStart = text.startIndex
            while let r = text.range(of: span.text, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                let s = text.distance(from: text.startIndex, to: r.lowerBound)
                let e = text.distance(from: text.startIndex, to: r.upperBound)
                for norm in ocrPage.normalizedBoxes(start: s, end: e) {
                    results.append((frame.pageRect(fromDisplay: norm), span))
                }
                searchStart = r.upperBound
            }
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

    private func saveSecurely(to url: URL, options: ExportOptions) -> URL? {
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
