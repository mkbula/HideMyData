import PDFKit

/// The text layer of a page as positioned runs, split wherever there is a column gap.
enum NativeTextReader {
    static func read(_ page: PDFPage, frame displayFrame: PageFrame) -> (runs: [TextRun], frame: PageFrame) {
        guard let string = page.string, let wordRegex = try? NSRegularExpression(pattern: #"\S+"#) else { return ([], displayFrame) }
        let text = string as NSString
        let frame = displayFrame.uprighted(for: directions(of: string, on: page, in: displayFrame))
        let sideways = frame.rotation % 180 != 0
        let aspect = sideways
            ? frame.bounds.height / max(1, frame.bounds.width)
            : frame.bounds.width / max(1, frame.bounds.height)

        var groups: [(range: NSRange, box: CGRect)] = []
        for match in wordRegex.matches(in: string, range: NSRange(location: 0, length: text.length)) {
            guard let bounds = page.selection(for: match.range)?.bounds(for: page), !bounds.isEmpty else { continue }
            let box = frame.displayRect(fromPage: bounds)
            if let last = groups.last {
                let height = max(last.box.height, box.height)
                let gap = (box.minX - last.box.maxX) * aspect
                let between = NSRange(location: NSMaxRange(last.range), length: match.range.location - NSMaxRange(last.range))
                let lineBreak = text.rangeOfCharacter(from: .newlines, range: between).location != NSNotFound
                if !lineBreak, abs(last.box.midY - box.midY) < height * 0.5, gap > -height, gap < height {
                    groups[groups.count - 1] = (NSUnionRange(last.range, match.range), last.box.union(box))
                    continue
                }
            }
            groups.append((match.range, box))
        }

        let runs = groups.map { group in
            let runText = text.substring(with: group.range)
            return TextRun(text: runText, box: group.box) { [weak page] range in
                guard let page, let local = Range(range, in: runText) else { return nil }
                let utf16 = NSRange(local, in: runText)
                let target = NSRange(location: group.range.location + utf16.location, length: utf16.length)
                guard let bounds = page.selection(for: target)?.bounds(for: page), !bounds.isEmpty else { return nil }
                return frame.displayRect(fromPage: bounds)
            }
        }
        return (runs, frame)
    }

    /// Which way a sample of longer words runs, from first letter to last, in points as displayed.
    private static func directions(of string: String, on page: PDFPage, in frame: PageFrame) -> [CGVector] {
        guard let regex = try? NSRegularExpression(pattern: #"\p{L}{5,}"#) else { return [] }
        let sideways = frame.rotation % 180 != 0
        let size = sideways ? CGSize(width: frame.bounds.height, height: frame.bounds.width) : frame.bounds.size
        return regex.matches(in: string, range: NSRange(string.startIndex..., in: string)).prefix(60).compactMap { match in
            let first = NSRange(location: match.range.location, length: 1)
            let last = NSRange(location: NSMaxRange(match.range) - 1, length: 1)
            guard let a = page.selection(for: first)?.bounds(for: page), let b = page.selection(for: last)?.bounds(for: page) else { return nil }
            let from = frame.displayRect(fromPage: a)
            let to = frame.displayRect(fromPage: b)
            return CGVector(dx: (to.midX - from.midX) * size.width, dy: (to.midY - from.midY) * size.height)
        }
    }
}

private extension Range where Bound == String.Index {
    init?(_ offsets: Range<Int>, in text: String) {
        guard offsets.lowerBound >= 0, offsets.upperBound <= text.count else { return nil }
        self = text.index(text.startIndex, offsetBy: offsets.lowerBound)..<text.index(text.startIndex, offsetBy: offsets.upperBound)
    }
}
