import Foundation

/// Cuts streamed text into pieces that can be spoken while the rest is still being written.
public struct SentenceChunker: Sendable {
    private var buffer = ""
    private var hasSpoken = false

    public init() {}

    public mutating func add(_ text: String) -> [String] {
        buffer += text
        var sentences: [String] = []
        while let end = nextBreak() {
            emit(String(buffer[..<end]), into: &sentences)
            buffer = String(buffer[end...])
        }
        return sentences
    }

    public mutating func flush() -> [String] {
        var sentences: [String] = []
        emit(buffer, into: &sentences)
        buffer = ""
        return sentences
    }

    private mutating func emit(_ text: String, into sentences: inout [String]) {
        let spoken = SpokenText.clean(text)
        guard spoken.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        sentences.append(spoken)
        hasSpoken = true
    }

    private func nextBreak() -> String.Index? {
        var index = buffer.startIndex
        while index < buffer.endIndex {
            let after = buffer.index(after: index)
            let character = buffer[index]
            if character.isNewline { return after }
            // Wait for the space: more digits or a closing quote may still be on their way.
            if after < buffer.endIndex, buffer[after].isWhitespace {
                if "!?…".contains(character) || (character == "." && !isAbbreviation(before: index)) { return after }
                if ".!?".contains(where: { index > buffer.startIndex && buffer[buffer.index(before: index)] == $0 }), "\"”»)".contains(character) { return after }
                // Start talking at the first comma of a long opening sentence instead of waiting for its end.
                if !hasSpoken, character == ",", buffer.distance(from: buffer.startIndex, to: index) >= 45 { return after }
            }
            index = after
        }
        return nil
    }

    private func isAbbreviation(before dot: String.Index) -> Bool {
        let word = buffer[..<dot].split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
        // In Turkish "3." is "third", so a number and a full stop don't end a sentence.
        return word.allSatisfy(\.isNumber) || word.count == 1
            || ["dr", "prof", "doç", "av", "sn", "vb", "vs", "örn", "no", "tel", "st", "cad", "sok", "mah", "alb", "yrd"].contains(word.lowercased())
    }
}

public enum SpokenText {
    /// Written by the API where a reply was cut off; not meant for the user.
    private static let interrupted = "This part of the response was interrupted before it finished."

    /// Drops what a voice shouldn't read out: markdown, links and emoji.
    public static func clean(_ text: String) -> String {
        guard !text.contains(interrupted) else { return "" }
        var text = text
        for (pattern, replacement) in [
            (#"\[([^\]]+)\]\([^)]+\)"#, "$1"),
            (#"https?://(www\.)?([^/\s]+)\S*"#, "$2"),
            // Without this, 5*3 would lose its star and be read as 53.
            (#"(\d)\s*\*\s*(?=\d)"#, "$1 × "),
            (#"[*_`#]+"#, ""),
            (#"^\s*[-•>]\s+"#, ""),
        ] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        text.unicodeScalars.removeAll { $0.properties.isEmojiPresentation || $0 == "\u{FE0F}" || $0 == "\u{200D}" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
