import CoreGraphics
import Foundation

/// Once an identifier is confirmed anywhere in a document, finds every other copy of it,
/// whatever separators it is printed with.
struct IdentifierTracer {
    private(set) var values: Set<String> = []

    /// Shorter values would match unrelated numbers.
    private static let minimumLength = 8
    private static let separators = #"[ \-–—‐‑.|\[\]/()]{0,3}"#

    mutating func confirm(_ value: String) {
        let clean = value.filter { $0.isLetter || $0.isNumber }
        guard clean.count >= Self.minimumLength, clean.filter(\.isNumber).count >= 7 else { return }
        values.insert(clean.uppercased())
    }

    private static let misreadDigit = #"[\dOoIlSB]"#
    private static let misreadRegex = try? NSRegularExpression(
        pattern: #"(?<![\w.,])"# + misreadDigit + #"(?:"# + separators + misreadDigit + #"){8}(?![\w]|\.\d|,\d{3}\b)"#
    )
    private static let digitFixes: [Character: Character] = ["O": "0", "o": "0", "I": "1", "l": "1", "S": "5", "B": "8"]

    func rects(in runs: [TextRun]) -> [CGRect] {
        let exact = values.compactMap { value in
            try? NSRegularExpression(
                pattern: #"(?<![A-Za-z0-9])"# + value.map { String($0) }.joined(separator: Self.separators) + #"(?![A-Za-z0-9])"#,
                options: .caseInsensitive
            )
        }
        let nineDigit = values.filter { $0.count == 9 && $0.allSatisfy(\.isNumber) }.map(Array.init)
        return runs.flatMap { run -> [CGRect] in
            guard run.text.filter(\.isNumber).count >= 7 else { return [] }
            let ranges = exact.flatMap { $0.characterRanges(in: run.text) } + misreads(in: run.text, nineDigit: nineDigit)
            return ranges.map { run.rect(for: $0) }
        }
    }

    /// Nine-digit numbers one digit away from a confirmed ID (including OCR letter confusions) are treated as misreads.
    private func misreads(in text: String, nineDigit: [[Character]]) -> [Range<Int>] {
        guard !nineDigit.isEmpty, let regex = Self.misreadRegex else { return [] }
        let characters = Array(text)
        return regex.characterRanges(in: text).filter { range in
            let token = characters[range].filter { $0.isLetter || $0.isNumber }
            guard token.count == 9, token.filter(\.isNumber).count >= 7 else { return false }
            let repaired = token.map { Self.digitFixes[$0] ?? $0 }
            return nineDigit.contains { known in zip(known, repaired).filter { $0 != $1 }.count <= 1 }
        }
    }
}
