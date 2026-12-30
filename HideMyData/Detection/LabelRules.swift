import CoreGraphics
import Foundation

/// Finds values that are only recognisable from the label printed next to them, such as a
/// nine-digit SSN with no separators. Works on positions, so it does not depend on reading order.
enum LabelRules {
    enum Kind: String {
        case ssn, ein, routing, account, license, birthDate, phone, pin, zip

        /// Long identifiers are worth hunting for on every other page. Dates, PINs and ZIPs are too short to be safe.
        var isTraceable: Bool {
            switch self {
            case .ssn, .ein, .routing, .account, .license, .phone: true
            case .birthDate, .pin, .zip: false
            }
        }
    }

    struct Hit {
        let kind: Kind
        let rect: CGRect
        /// Letters and digits only.
        let value: String
    }

    private struct Rule {
        let kind: Kind
        let label: NSRegularExpression
        let value: NSRegularExpression
        /// How far below its label a value may sit, as a fraction of page height. Table columns need more.
        let reach: CGFloat
    }

    private struct Candidate {
        let run: Int
        let range: Range<Int>
        let rect: CGRect
        /// The whole printed line, if it is short enough to be a caption rather than a sentence.
        let caption: CGRect
        let value: String
    }

    // MARK: - Rules

    // OCR confuses a few letters with digits, so nine-digit IDs accept them and `isPlausible` checks the total.
    private static let nineDigits = #"(?<![\w.,$])[\dOoIlSB](?:[ \-–—‐‑.|\[\]/]{0,3}[\dOoIlSB]){8}(?![\w]|\.\d|,\d{3}\b)"#

    private static let birthDateValue =
        #"(?<![\w.,$])(?:\d{4}[ /\-.]\d{1,2}[ /\-.]\d{1,2}|\d{1,2}[ /\-.]{1,3}\d{1,2}[ /\-.]{1,3}\d{2,4}|\d{8}"#
        + #"|(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2},?\s+\d{2,4})(?![\w]|\.\d|,\d{3}\b)"#

    private static let rules: [Rule] = [
        rule(.ssn, label: #"soc\w*\s+secur\w*|\bSS[NH]s?\b|\bI?TINs?\b|taxpayer\s+id\w*|identifying\s+num\w*"#, value: nineDigits, reach: 0.12),
        rule(.ein, label: #"\bF?E[Il1]Ns?\b|employer\W*s?\s+id\w*|federal\s+(?:employer\s+)?id\w*|identifying\s+num\w*"#, value: nineDigits, reach: 0.12),
        rule(.routing, label: #"\brouting\b|\bRTN\b|\bABA\b"#, value: nineDigits, reach: 0.035),
        rule(.account, label: #"\bacc(?:oun)?t\.?\s*(?:number|num|no\b|#)"#,
             value: #"(?<![\w.,$])(?=(?:[A-Z\- ]*\d){6})[A-Z0-9](?:[ \-]?[A-Z0-9]){5,19}(?![\w]|\.\d|,\d{3}\b)"#, reach: 0.035, valueOptions: .caseInsensitive),
        rule(.license, label: #"driver\W*s?\s+lic\w*|\blicen[sc]e\s+(?:number|num|no\b|#)|\bstate\s+id\b"#,
             value: #"(?<![\w.,$])(?=(?:[A-Z\- ]*\d){6})[A-Z0-9](?:[ \-]?[A-Z0-9]){6,19}(?![\w]|\.\d|,\d{3}\b)"#, reach: 0.035, valueOptions: .caseInsensitive),
        rule(.birthDate, label: #"date\s+of\s+birth|birth\s*date|\bDOB\b"#, value: birthDateValue, reach: 0.12, valueOptions: .caseInsensitive),
        rule(.phone, label: #"phone|\btel\b|\bfax\b|\bmobile\b"#,
             value: #"(?<![\w.,$])\(?\d{3}\)?[ \-.]{0,3}\d{3}[ \-.]{0,3}\d{4}(?![\w]|\.\d|,\d{3}\b)"#, reach: 0.035),
        rule(.pin, label: #"\bPIN\b"#, value: #"(?<![\w.,$\-])\d{4,6}(?![\w\-]|\.\d|,\d{3}\b)"#, reach: 0.03),
        rule(.zip, label: #"\bzip\b"#, value: #"(?<![\w.,$\-])\d{5}(?:[ \-]{0,3}\d{4})?(?![\w\-]|\.\d|,\d{3}\b)"#, reach: 0.03)
    ]

    private static func rule(_ kind: Kind, label: String, value: String, reach: CGFloat, valueOptions: NSRegularExpression.Options = []) -> Rule {
        Rule(kind: kind, label: compile(label, .caseInsensitive), value: compile(value, valueOptions), reach: reach)
    }

    private static func compile(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid built-in pattern: \(pattern)")
        }
    }

    // MARK: - Matching

    static func hits(in runs: [TextRun]) -> [Hit] {
        var hits: [Hit] = []
        for rule in rules {
            let labels = matches(of: rule.label, in: runs)
            guard !labels.isEmpty else { continue }
            let values = matches(of: rule.value, in: runs).filter { isPlausible($0.value, for: rule.kind) }
            for value in values where labels.contains(where: { isLabel($0, for: value, reach: rule.reach, runs: runs) }) {
                hits.append(Hit(kind: rule.kind, rect: value.rect, value: digitsRestored(value.value, for: rule.kind)))
            }
        }
        return hits
    }

    private static func matches(of regex: NSRegularExpression, in runs: [TextRun]) -> [Candidate] {
        runs.enumerated().flatMap { index, run in
            regex.characterRanges(in: run.text).map { range in
                let value = String(Array(run.text)[range]).filter { $0.isLetter || $0.isNumber }
                let rect = run.rect(for: range)
                return Candidate(run: index, range: range, rect: rect, caption: run.text.count <= 60 ? run.box : rect, value: value)
            }
        }
    }

    private static func isPlausible(_ value: String, for kind: Kind) -> Bool {
        switch kind {
        case .ssn, .ein, .routing: value.filter(\.isNumber).count >= 7
        default: true
        }
    }

    private static func digitsRestored(_ value: String, for kind: Kind) -> String {
        guard kind == .ssn || kind == .ein || kind == .routing else { return value }
        let fixes: [Character: Character] = ["O": "0", "o": "0", "I": "1", "l": "1", "S": "5", "B": "8"]
        return String(value.map { fixes[$0] ?? $0 })
    }

    private static func isLabel(_ label: Candidate, for value: Candidate, reach: CGFloat, runs: [TextRun]) -> Bool {
        if label.run == value.run {
            let charGap = value.range.lowerBound - label.range.upperBound
            return charGap >= 0 && charGap <= 30 && (value.rect.minX - label.rect.maxX) < 0.28
        }

        let height = max(label.rect.height, value.rect.height)
        let sameRow = abs(label.rect.midY - value.rect.midY) < height * 0.7
        if sameRow {
            let gap = value.rect.minX - label.rect.maxX
            guard gap > -0.02, gap < 0.45 else { return false }
            // Reject values preceded by an unrelated word in another column (e.g. "Lot 313370000").
            if value.range.lowerBound > 0 {
                let prefix = String(Array(runs[value.run].text)[..<value.range.lowerBound])
                if prefix.contains(where: \.isLetter) { return false }
            }
            let blocked = runs.enumerated().contains { index, other in
                guard index != label.run, index != value.run else { return false }
                return abs(other.box.midY - label.rect.midY) < height * 0.7
                    && other.box.minX >= label.rect.maxX - 0.005
                    && other.box.maxX <= value.rect.minX + 0.005
            }
            return !blocked
        }
        let aligned = value.rect.minX < label.caption.maxX + 0.08 && value.rect.maxX > label.caption.minX - 0.04
        let drop = label.rect.minY - value.rect.maxY
        if aligned && drop > -height * 0.6 && drop < reach { return true }
        // Also accept values printed directly above a fill-in line's caption.
        let rise = value.rect.minY - label.rect.maxY
        return aligned && rise > -height * 0.6 && rise < min(reach, 0.03)
    }
}

extension NSRegularExpression {
    /// Matches as character offsets, which is how the rest of the app addresses text.
    func characterRanges(in text: String) -> [Range<Int>] {
        matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            return lower..<(lower + text.distance(from: range.lowerBound, to: range.upperBound))
        }
    }
}
