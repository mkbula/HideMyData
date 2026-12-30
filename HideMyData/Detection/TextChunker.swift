import Foundation

/// Splits long text into overlapping pieces. The model silently ignores anything past its
/// token limit, so a dense page has to be fed to it in parts.
nonisolated enum TextChunker {
    struct Chunk: Equatable {
        let text: String
        let offset: Int
    }

    /// `maxLength` and `overlap` are in characters. Breaks at a line end or space where possible.
    static func chunks(_ text: String, maxLength: Int = 1500, overlap: Int = 250) -> [Chunk] {
        let characters = Array(text)
        guard characters.count > maxLength else { return text.isEmpty ? [] : [Chunk(text: text, offset: 0)] }

        var result: [Chunk] = []
        var start = 0
        while start < characters.count {
            var end = min(start + maxLength, characters.count)
            if end < characters.count {
                let window = characters[(end - overlap / 2)..<end]
                if let cut = window.lastIndex(where: \.isNewline) ?? window.lastIndex(of: " ") { end = cut + 1 }
            }
            result.append(Chunk(text: String(characters[start..<end]), offset: start))
            if end == characters.count { break }

            var next = end - overlap
            if let boundary = characters[next..<(next + overlap / 2)].firstIndex(where: \.isWhitespace) { next = boundary + 1 }
            start = next
        }
        return result
    }
}
