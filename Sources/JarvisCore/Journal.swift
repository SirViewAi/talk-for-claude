import Foundation

/// What was said and done, in words. When a conversation gets too long or goes cold, the next one
/// starts from this instead of from every old screenshot.
public struct Journal: Sendable {
    public enum Speaker: String, Sendable { case user, assistant, action }

    public struct Entry: Equatable, Sendable, Identifiable {
        public let id: Int
        public let speaker: Speaker
        public var text: String
        public let date: Date
    }

    public private(set) var entries: [Entry] = []
    private var nextID = 0

    public init() {}

    /// `continues` adds to the previous entry when it is by the same speaker, for answers that arrive in pieces.
    /// Returns the entry's id.
    @discardableResult
    public mutating func add(_ speaker: Speaker, _ text: String, continues: Bool = false, at date: Date = .now) -> Int {
        guard !text.isEmpty else { return nextID }
        if continues, let last = entries.last, last.speaker == speaker {
            entries[entries.count - 1].text += " " + text
        } else {
            entries.append(Entry(id: nextID, speaker: speaker, text: text, date: date))
            nextID += 1
        }
        if entries.count > 400 { entries.removeFirst(100) }
        return entries[entries.count - 1].id
    }

    /// The latest entries as text, oldest first, within `limit` characters.
    public func summary(limit: Int = 9000, without left: Set<Int> = []) -> String {
        var lines: [String] = []
        var length = 0
        for entry in entries.reversed() where !left.contains(entry.id) {
            let line = "\(entry.speaker.rawValue): \(entry.text)"
            length += line.count + 1
            if length > limit { break }
            lines.append(line)
        }
        return lines.reversed().joined(separator: "\n")
    }
}
