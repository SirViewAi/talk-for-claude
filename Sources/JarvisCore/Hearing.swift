import Foundation

/// Words as they are compared: lowercase, no accents, no punctuation, no Turkish suffix after an apostrophe.
func words(_ text: String) -> [String] {
    text.lowercased(with: Locale(identifier: "tr_TR"))
        .replacingOccurrences(of: "ı", with: "i")
        .folding(options: .diacriticInsensitive, locale: nil)
        .split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }
        .compactMap { word in word.split(whereSeparator: { $0 == "'" || $0 == "’" }).first.map(String.init) }
}

/// How many letters have to change to turn one word into the other.
public func editDistance(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
    var row = Array(0...b.count)
    for i in 1...a.count {
        var diagonal = row[0]
        row[0] = i
        for j in 1...b.count {
            let above = row[j]
            row[j] = a[i - 1] == b[j - 1] ? diagonal : min(diagonal, above, row[j - 1]) + 1
            diagonal = above
        }
    }
    return row[b.count]
}

public enum WakeWord {
    // Heard for "Jarvis" by the Turkish recogniser, but more than one letter away from it.
    private static let misheard: Set<String> = ["cervis", "carviz", "jarvi", "carvi"]

    private static func matches(_ word: String) -> Bool {
        // "servis" is an everyday Turkish word and two letters away, so the limit has to stay at one.
        editDistance(word, "jarvis") <= 1 || misheard.contains(word)
    }

    /// What was said before and after the name, or nil when the name wasn't said.
    public static func split(_ text: String) -> (before: String, after: String)? {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        for index in tokens.indices {
            var end = index
            if !matches(words(tokens[index]).first ?? "") {
                // The name is sometimes split in two: "car vis".
                guard index + 1 < tokens.count,
                    matches(words(tokens[index] + tokens[index + 1]).first ?? ""), tokens[index].count <= 4
                else { continue }
                end = index + 1
            }
            var before = Array(tokens[..<index])
            if let last = before.last, ["hey", "hay", "ey", "he", "tamam"].contains(words(last).first ?? "") { before.removeLast() }
            func join(_ tokens: some Sequence<String>) -> String {
                tokens.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?:;-"))
            }
            return (join(before), join(tokens[(end + 1)...]))
        }
        return nil
    }

    /// The request without the name, or nil when the name wasn't said. "Saat kaç Jarvis?" gives "Saat kaç".
    /// With words on both sides everything stays, because either can turn the meaning around: "Gönderme
    /// Jarvis lütfen".
    public static func strip(from text: String) -> String? {
        guard let (before, after) = split(text) else { return nil }
        return before.isEmpty || after.isEmpty ? before + after : text
    }
}

public enum StopPhrase {
    private static let core: Set<String> = ["dur", "durdur", "dursana", "sus", "sussana", "yeter", "yeterli", "iptal", "vazgec", "bekle", "stop", "kes"]
    private static let filler: Set<String> = [
        "tamam", "sesini", "sessiz", "ol", "et", "artik", "lutfen", "hadi", "bi", "bir", "dakika", "saniye", "hemen", "jarvis",
    ]

    /// Whether the whole sentence only means "stop". "Müziği durdur" is a request, not a stop.
    public static func matches(_ text: String) -> Bool { matches(words(text)) }

    static func matches(_ heard: [String]) -> Bool {
        if heard == ["sessiz", "ol"] { return true }
        return !heard.isEmpty && heard.count <= 5
            && heard.contains(where: core.contains) && heard.allSatisfy { core.contains($0) || filler.contains($0) }
    }

    static func isStop(_ word: String) -> Bool { core.contains(word) }
}

public enum Echo {
    /// Whether what the microphone heard is the assistant's own voice coming back from the speakers.
    public static func matches(heard: String, spoken: String) -> Bool {
        let (heard, spoken) = (words(heard), words(spoken))
        return !heard.isEmpty && Double(heard.count { contains($0, spoken) }) >= 0.6 * Double(heard.count)
    }

    static func contains(_ word: String, _ spoken: [String]) -> Bool {
        spoken.contains { $0 == word || (word.count >= 4 && editDistance($0, word) <= word.count / 4) }
    }
}

/// Decides whether something the microphone picked up was meant for the assistant.
public struct Attention: Sendable {
    public enum Mode: String, CaseIterable, Sendable, Identifiable {
        case wakeWord, always, holdToTalk
        public var id: String { rawValue }
    }

    public enum Activity: Sendable { case idle, thinking, speaking, acting }

    public struct Heard: Sendable {
        public var text: String
        public var alternatives: [String]
        /// 0 to 1, averaged over the words.
        public var confidence: Double

        public init(_ text: String, alternatives: [String] = [], confidence: Double = 1) {
            self.text = text
            self.alternatives = alternatives
            self.confidence = confidence
        }
    }

    public struct Situation: Sendable {
        public var mode: Mode
        public var activity: Activity
        /// The assistant has just answered or been called, so the name isn't needed.
        public var isConversing: Bool
        /// The talk key is held down.
        public var isHeld: Bool
        /// The voice comes out of speakers the microphone can hear, not headphones.
        public var echoes: Bool
        /// What the assistant was saying itself while this was heard. Empty when it was quiet.
        public var ownWords: String
        /// The user stopped the assistant a moment ago.
        public var hasJustStopped: Bool

        public init(
            mode: Mode, activity: Activity = .idle, isConversing: Bool = false, isHeld: Bool = false,
            echoes: Bool = false, ownWords: String = "", hasJustStopped: Bool = false
        ) {
            self.mode = mode
            self.activity = activity
            self.isConversing = isConversing
            self.isHeld = isHeld
            self.echoes = echoes
            self.ownWords = ownWords
            self.hasJustStopped = hasJustStopped
        }
    }

    public enum Decision: Equatable, Sendable {
        case ignore
        /// Go quiet and let go of the mouse.
        case stop
        /// Only the name was said: stop, and wait for the request.
        case listen
        case command(String)
    }

    public static func decide(_ heard: Heard, in now: Situation) -> Decision {
        let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let said = Set(words(text))
        guard !said.isEmpty else { return .ignore }
        // A lone uncertain word is more likely a noise than an answer. The recogniser hears "evet" in silence,
        // up to 0.67 sure of it, and "evet" can approve something. Real words get 0.7 and more even when whispered.
        let isSure = heard.confidence >= (said.count == 1 ? 0.8 : 0.45)
        if now.isHeld {
            if StopPhrase.matches(text) { return .stop }
            return isSure ? .command(WakeWord.strip(from: text).flatMap { $0.isEmpty ? nil : $0 } ?? text) : .ignore
        }
        if now.mode == .holdToTalk && now.activity == .idle && !now.isConversing { return .ignore }
        if !now.ownWords.isEmpty, let decision = decideOverOwnVoice(heard, in: now) { return decision }

        // The recogniser tends to drop a short last word, but keeps it among the alternatives.
        let saysStop = StopPhrase.matches(text) || heard.alternatives.contains { StopPhrase.matches($0) && WakeWord.strip(from: $0) != nil }
        // "Jarvis dur" is never a request, not even when there is nothing left to stop. "Jarvis durdur" is one
        // then: something else is playing.
        let meansSomethingElse = now.activity == .idle && !now.isConversing && !now.hasJustStopped && said.contains("durdur")
        if saysStop, !meansSomethingElse, now.activity != .idle || now.isConversing || WakeWord.strip(from: text) != nil { return .stop }

        if let request = WakeWord.strip(from: text) ?? heard.alternatives.lazy.compactMap(WakeWord.strip).first {
            return words(request).isEmpty ? .listen : .command(request)
        }

        switch now.activity {
        case .idle: return (now.isConversing || now.mode == .always) && isSure ? .command(text) : .ignore
        case .speaking: return !now.echoes && now.mode != .holdToTalk && isSure ? .command(text) : .ignore
        // Someone who goes on right after a request is still making it.
        case .thinking: return now.isConversing && isSure ? .command(text) : .ignore
        case .acting: return .ignore
        }
    }

    /// Whether the name was said, by the user and not by the assistant itself.
    public static func isCalled(_ heard: Heard, in now: Situation) -> Bool {
        WakeWord.split(now.ownWords) == nil && ([heard.text] + heard.alternatives).contains { WakeWord.split($0) != nil }
    }

    /// Its own voice may be in what was heard, and garbled: "saat üçü on geçiyor" comes back as "saat 3:10". So
    /// over speakers the words can't tell, and only its name or a plain "dur" counts. Nil when all of it must
    /// have come from the user.
    private static func decideOverOwnVoice(_ heard: Heard, in now: Situation) -> Decision? {
        let own = words(now.ownWords)
        if isCalled(heard, in: now) {
            let calls = ([heard.text] + heard.alternatives).compactMap(WakeWord.split)
            guard now.echoes || calls.contains(where: { Echo.matches(heard: $0.before, spoken: now.ownWords) }) else { return nil }
            // It went on talking for a moment, so its words can also follow the name.
            let rests = calls.map { words($0.after).filter { StopPhrase.isStop($0) || !Echo.contains($0, own) } }
            if rests.contains(where: StopPhrase.matches) { return .stop }
            return rests[0].isEmpty ? .listen : .command(calls[0].after)
        }
        let said = words(heard.text)
        if now.echoes {
            // While it is still being recognised, "yeterli" can look like "yeter".
            let rest = said.filter { word in !Echo.contains(word, own) && !own.contains { $0.hasPrefix(word) } }
            return StopPhrase.matches(rest) ? .stop : .ignore
        }
        // Speakers can be taken for headphones, so this is checked even when no echo is expected. Only a short
        // answer after it has finished may repeat its words then.
        return (now.activity == .speaking || said.count >= 3) && Echo.matches(heard: heard.text, spoken: now.ownWords) ? .ignore : nil
    }
}
