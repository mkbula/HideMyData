import CoreGraphics
import Foundation

/// Finds people's names and addresses from the captions printed next to them, then finds the
/// same names elsewhere, including reordered ones ("Last First & Spouse") and relatives who share a surname.
struct NameFinder {
    /// Words the document also prints in lowercase. "Savings" is not a surname if "savings" appears too.
    private var commonWords: Set<String>
    private var known: Set<String> = []
    private var surnames: Set<String> = []
    private var ambiguous: Set<String> = []

    /// Capitalised words that are common on US forms but may never appear there in lowercase.
    private static let structuralFormWords: Set<String> = Set("""
        alabama alaska arizona arkansas california colorado connecticut delaware florida hawaii idaho illinois indiana iowa kansas \
        kentucky louisiana maine maryland massachusetts michigan minnesota mississippi missouri nebraska nevada hampshire \
        jersey mexico york ohio oklahoma oregon pennsylvania rhode island tennessee texas utah vermont wisconsin \
        wyoming new north south east west city state states united internal revenue service department treasury form schedule \
        social security medicare medicaid federal tax return income your spouse name address zip code irs omb llc inc corp company \
        january february march july september october november december single married head household child \
        son daughter parent total amount line page part box date number yes no see attach attachment dummy test \
        checking savings account bank credit union trust medical hospital clinic center general summary record plan services \
        solutions group employer employee provider patient client member applicant tenant insured street avenue road drive \
        boulevard apt suite floor building local national office agency division section statement report balance payment \
        deposit withdrawal transfer fee interest principal insurance policy claim benefit benefits coverage deductible copay \
        facility billing invoice receipt order item description quantity unit price subtotal discount shipping handling \
        signature signed printed please enter check select none other optional required voluntary information details \
        personal business corporate individual joint filing status exempt deduction refund owed paid due year month day \
        phone telephone fax mobile email website routing direct type tin ssn ein ptin dob pin id home first last middle initial \
        placeholder industries
        """.split(separator: " ").map(String.init))
    /// Places and months that are common on forms, yet also appear frequently as real human names.
    private static let nameableFormWords: Set<String> = [
        "april", "august", "carolina", "dakota", "georgia", "june", "may", "montana", "virginia", "washington"
    ]
    private static let formWords: Set<String> = structuralFormWords.union(nameableFormWords)
    private static let connectors: Set<String> = ["&", "and", ",", "or"]
    private static let suffixes: Set<String> = ["JR", "SR", "II", "III", "IV"]

    private static let nameCaption = regex(#"""
        \bnames?(?:\s*\(s\))?\s+(?:as\s+)?shown|\b(?:first|last)\s+name|\byour\s+name|\(1\)\s*name|\bpaid\s+preparer\b\
        |\bnames?\s+of\s+(?:dependent|child|person|spouse|taxpayer|proprietor)\
        |\b(?:preparer|spouse|employee|dependent|taxpayer|person|provider|owner|designee|client|patient|customer|member|applicant|tenant|insured|full)\W{0,2}s?\s+name
        """#.replacingOccurrences(of: "\\\n", with: ""), .caseInsensitive)
    private static let addressCaption = regex(#"\bcity\s*,\s*town|\bcity\s+or\s+town|\b(?:home|street|mailing|present|permanent)\s+address|\baddress\s*\(number"#, .caseInsensitive)
    private static let word = regex(#"\p{L}[\p{L}'’\-]*|&|,|\S+"#)
    /// Skips email and web addresses, which spell people's names in lowercase.
    private static let lowercaseWord = regex(#"(?<![\p{L}\p{N}.@/\-])\p{Ll}{3,}(?![\p{L}\p{N}@/\-]|\.\p{L})"#)

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid built-in pattern: \(pattern)")
        }
    }

    init(documentRuns: [TextRun]) {
        commonWords = Self.formWords
        for run in documentRuns {
            let characters = Array(run.text)
            for range in Self.lowercaseWord.characterRanges(in: run.text) { commonWords.insert(String(characters[range])) }
        }
    }

    // MARK: - Learning names

    /// Learns the names in `text`, which something else already identified as naming one or more people.
    mutating func confirm(_ text: String) {
        guard !text.contains(where: \.isNumber) else { return }
        for person in text.replacingOccurrences(of: " and ", with: "&").split(separator: "&") {
            let tokens = Self.words(in: String(person)).map(\.text)
            let names = tokens.filter { isNameWord($0) && !Self.suffixes.contains($0.uppercased()) }
            let withoutSuffixes = tokens.filter { $0 != "." && !Self.suffixes.contains($0.uppercased()) }
            let hasNameAfterComma = withoutSuffixes.firstIndex(of: ",").map { idx in
                withoutSuffixes.dropFirst(idx + 1).contains { $0.count >= 2 && $0 != "," }
            } ?? false
            // "Will Testerly" is a name even if "will" is a word here. "Personal Savings" is not one if "savings" is.
            let last = hasNameAfterComma ? withoutSuffixes.first : withoutSuffixes.last { $0.count >= 2 && $0 != "," }
            guard withoutSuffixes.count >= 2, let last, isCaptionedNameWord(last) else { continue }
            guard !names.isEmpty || isNameWord(last) else { continue }
            known.formUnion(names.map { $0.uppercased() })
            ambiguous.formUnion(
                withoutSuffixes
                    .filter { isCaptionedNameWord($0) && commonWords.contains($0.lowercased()) }
                    .map { $0.uppercased() }
            )
            if isNameWord(last) {
                surnames.insert(last.uppercased())
            }
        }
    }

    private func isNameWord(_ word: String) -> Bool {
        word.count >= 2 && word.first?.isUppercase == true && word.allSatisfy { $0.isLetter || "'’-".contains($0) } && !commonWords.contains(word.lowercased())
    }

    private func isCaptionedNameWord(_ word: String) -> Bool {
        word.count >= 2 && word.first?.isUppercase == true
            && word.allSatisfy { $0.isLetter || "'’-".contains($0) }
            && !Self.structuralFormWords.contains(word.lowercased())
    }

    /// A first name such as "Will" that the document also uses as a word. Only trusted right next to a known surname.
    private func isAmbiguousName(_ word: String) -> Bool { ambiguous.contains(word.uppercased()) && word.first?.isUppercase == true }

    private static func withoutPossessive(_ word: String) -> String {
        word.replacingOccurrences(of: "['’]s$", with: "", options: [.regularExpression, .caseInsensitive]).uppercased()
    }

    private static func words(in text: String) -> [(text: String, range: Range<Int>)] {
        let characters = Array(text)
        return word.characterRanges(in: text).map { (String(characters[$0]), $0) }
    }

    // MARK: - Captions

    /// Values printed under or beside a name or address caption. Names found this way are learned.
    mutating func captionedRects(in runs: [TextRun]) -> [CGRect] {
        let nameCaptions = runs.filter { !Self.nameCaption.characterRanges(in: $0.text).isEmpty }
        let addressCaptions = runs.filter { !Self.addressCaption.characterRanges(in: $0.text).isEmpty }
        var rects: [CGRect] = []
        for run in runs {
            if let inline = inlineValue(after: Self.nameCaption, in: run.text), looksLikeName(inline.text) {
                rects.append(run.rect(for: inline.range))
                confirm(inline.text)
            } else if let inline = inlineValue(after: Self.addressCaption, in: run.text), looksLikeAddress(inline.text) {
                rects.append(run.rect(for: inline.range))
            } else if looksLikeName(run.text), nameCaptions.contains(where: { Self.isCaption($0.box, for: run.box) }) {
                rects.append(run.box)
                confirm(run.text)
            } else if looksLikeAddress(run.text), addressCaptions.contains(where: { Self.isCaption($0.box, for: run.box) }) {
                rects.append(run.box)
            }
        }
        return rects
    }

    private func inlineValue(after caption: NSRegularExpression, in text: String) -> (text: String, range: Range<Int>)? {
        guard let match = caption.characterRanges(in: text).first else { return nil }
        let chars = Array(text)
        var start = match.upperBound
        while start < chars.count, " \t:–—-".contains(chars[start]) { start += 1 }
        var end = chars.count
        while end > start, chars[end - 1].isWhitespace { end -= 1 }
        guard start < end else { return nil }
        return (String(chars[start..<end]), start..<end)
    }

    private func looksLikeName(_ text: String) -> Bool {
        let tokens = Self.words(in: text).map(\.text).filter { $0 != "." }
        guard (1...9).contains(tokens.count) else { return false }
        let allValid = tokens.allSatisfy {
            isCaptionedNameWord($0) || Self.isInitial($0) || Self.connectors.contains($0) || Self.suffixes.contains($0.uppercased())
        }
        guard allValid else { return false }
        if tokens.contains(where: isNameWord) { return true }
        let wordCount = tokens.filter { isCaptionedNameWord($0) && !Self.suffixes.contains($0.uppercased()) }.count
        return wordCount >= 2 && tokens.contains { Self.nameableFormWords.contains($0.lowercased()) }
    }

    private func looksLikeAddress(_ text: String) -> Bool {
        guard text.count <= 60, let first = text.first, first.isUppercase || first.isNumber else { return false }
        if first.isNumber { return text.range(of: #"^\d+[A-Za-z]? +[A-Za-z0-9]"#, options: .regularExpression) != nil && !text.hasSuffix(".") }
        let tokens = Self.words(in: text).map(\.text).filter { $0.count > 2 && $0.allSatisfy(\.isLetter) }
        return !tokens.isEmpty && tokens.allSatisfy(isNameWord)
    }

    private static func isInitial(_ word: String) -> Bool { word.count == 1 && word.first?.isUppercase == true }

    private static func isCaption(_ caption: CGRect, for value: CGRect) -> Bool {
        let height = max(caption.height, value.height)
        if abs(caption.midY - value.midY) < height * 0.7 {
            let gap = value.minX - caption.maxX
            return gap > -0.01 && gap < 0.12
        }
        let drop = caption.minY - value.maxY
        return value.minX > caption.minX - 0.03 && value.minX < caption.maxX && drop > -height * 0.6 && drop < 0.045
    }

    // MARK: - Tracing

    func tracedRects(in runs: [TextRun]) -> [CGRect] {
        guard !known.isEmpty else { return [] }
        return runs.flatMap { run in namedRanges(in: run.text).map { run.rect(for: $0) } }
    }

    func namedRanges(in text: String) -> [Range<Int>] {
        let tokens = Self.words(in: text)
        let isKnown = tokens.map { known.contains(Self.withoutPossessive($0.text)) && $0.text.first?.isUppercase == true }
        let isSurname = tokens.map { surnames.contains(Self.withoutPossessive($0.text)) && $0.text.first?.isUppercase == true }
        let isInitialDot = tokens.indices.map { i in i > 0 && tokens[i].text == "." && Self.isInitial(tokens[i - 1].text) }

        // An unknown capitalised word belongs to the name if it sits next to a known surname, give or take an initial.
        let isRelative = tokens.indices.map { i -> Bool in
            guard !isKnown[i] else { return false }
            let word = tokens[i].text
            if isAmbiguousName(word), [i - 1, i + 1].contains(where: { tokens.indices.contains($0) && isKnown[$0] }) { return true }
            guard isNameWord(word) || isAmbiguousName(word) else { return false }
            return [i - 1, i + 1].contains { tokens.indices.contains($0) && isSurname[$0] }
                || [(i - 1, i - 2), (i + 1, i + 2)].contains { tokens.indices.contains($1) && Self.isInitial(tokens[$0].text) && isSurname[$1] }
                || (tokens.indices.contains(i + 3) && Self.isInitial(tokens[i + 1].text) && tokens[i + 2].text == "." && isSurname[i + 3])
                || (tokens.indices.contains(i - 3) && tokens[i - 1].text == "." && Self.isInitial(tokens[i - 2].text) && isSurname[i - 3])
        }
        let isName = tokens.indices.map { isKnown[$0] || isRelative[$0] }

        var ranges: [Range<Int>] = []
        var i = 0
        while i < tokens.count {
            guard isName[i] else { i += 1; continue }
            var end = i
            var names = 1
            var j = i + 1
            while j < tokens.count, isName[j] || Self.isInitial(tokens[j].text) || isInitialDot[j] || Self.connectors.contains(tokens[j].text) {
                if isName[j] { names += 1 }
                if !Self.connectors.contains(tokens[j].text) { end = j }
                j += 1
            }
            let fillsRun = i == 0 && end == tokens.count - 1
            if names >= 2 || fillsRun { ranges.append(tokens[i].range.lowerBound..<tokens[end].range.upperBound) }
            i = j
        }
        return ranges
    }
}
