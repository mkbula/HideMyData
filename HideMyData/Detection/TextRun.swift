import CoreGraphics
import Foundation

/// A piece of text at a known place on the page, from the PDF's text layer or from OCR.
/// Rects are fractions of the page (0...1) with the origin at the bottom left.
struct TextRun {
    let text: String
    let box: CGRect
    /// Where a range of character offsets sits on the page.
    let locate: (Range<Int>) -> CGRect?

    func rect(for range: Range<Int>) -> CGRect { locate(range) ?? box }
}

extension TextRun {
    /// Forms often print one digit per box, or a wide gap between number groups, and those
    /// come back as separate runs. Joins short digit-only neighbours on a row into one run.
    static func joiningSplitDigits(_ runs: [TextRun], aspect: CGFloat = 1) -> [TextRun] {
        let pieces = runs
            .filter { run in
                let trimmed = run.text.trimmingCharacters(in: .whitespaces)
                if trimmed.count == 1, let ch = trimmed.first, "OoIlSB".contains(ch) { return true }
                let digits = run.text.filter(\.isNumber).count
                return (1...6).contains(digits) && run.text.allSatisfy { $0.isNumber || " -–—|[]".contains($0) }
            }
            .sorted { $0.box.minX < $1.box.minX }
        var used = Set<Int>()
        var joined: [TextRun] = []

        for i in pieces.indices where !used.contains(i) {
            var group = [pieces[i]]
            var last = pieces[i].box
            for j in pieces.indices where j > i && !used.contains(j) {
                let next = pieces[j].box
                let height = max(last.height, next.height)
                let sameRow = abs(next.midY - last.midY) < height * 0.5
                let gap = (next.minX - last.maxX) * aspect
                guard sameRow, gap > -height * 0.5, gap < height * 3 else { continue }
                group.append(pieces[j])
                used.insert(j)
                last = next
            }
            if group.count > 1 { joined.append(merge(group)) }
        }
        return joined
    }

    private static func merge(_ parts: [TextRun]) -> TextRun {
        var text = ""
        var starts: [Int] = []
        for part in parts {
            if !text.isEmpty { text += " " }
            starts.append(text.count)
            text += part.text
        }
        let box = parts.dropFirst().reduce(parts[0].box) { $0.union($1.box) }
        return TextRun(text: text, box: box) { range in
            var result: CGRect?
            for (part, start) in zip(parts, starts) {
                let lower = max(range.lowerBound, start) - start
                let upper = min(range.upperBound, start + part.text.count) - start
                guard lower < upper else { continue }
                let rect = part.rect(for: lower..<upper)
                result = result?.union(rect) ?? rect
            }
            return result
        }
    }
}
