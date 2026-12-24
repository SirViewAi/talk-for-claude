import Foundation

/// Finds where someone starts and stops talking, so that only those stretches are transcribed.
///
/// Besides saving work, this matters for safety: given pure silence, the recogniser makes up words.
public struct VoiceGate: Sendable {
    public enum Change: Equatable, Sendable { case none, began, ended }

    public static let sampleRate = 16_000
    /// 20 ms.
    public static let frameLength = 320
    private static let frameSeconds = Double(frameLength) / Double(sampleRate)
    private static let longest = 30.0

    /// How long a pause ends the sentence, in seconds.
    public var endSilence: Double
    public private(set) var isOpen = false
    /// Loudness on a scale made for showing, 0 to 1.
    public private(set) var level: Float = 0

    private var floor: Float = 0.0015
    private var loudFrames: [Bool] = []
    /// The last three seconds.
    private var recent: [Float] = []
    private var silence = 0.0
    private var length = 0.0

    public init(endSilence: Double = 0.75) { self.endSilence = endSilence }

    public mutating func process(_ frame: [Int16]) -> Change {
        let loudness = Self.loudness(frame)
        level = max(min((20 * log10(max(loudness, 1e-6)) + 58) / 40, 1), 0)
        return isOpen ? continueSpeech(loudness) : waitForSpeech(loudness)
    }

    /// Starts over, for example after the talk key has been released.
    public mutating func close() {
        isOpen = false
        loudFrames = []
    }

    private mutating func waitForSpeech(_ loudness: Float) -> Change {
        loudFrames.append(loudness > max(floor * 3.2, 0.0035))
        if loudFrames.count > 6 { loudFrames.removeFirst() }
        // Follow the room down quickly and up slowly, so speech doesn't raise its own threshold.
        floor += (loudness - floor) * (loudness < floor ? 0.25 : 0.01)
        guard loudFrames.count(where: \.self) >= 4 else { return .none }
        isOpen = true
        silence = 0
        length = 0
        recent = []
        return .began
    }

    private mutating func continueSpeech(_ loudness: Float) -> Change {
        length += Self.frameSeconds
        recent.append(loudness)
        if recent.count > 150 { recent.removeFirst() }
        let sorted = recent.sorted()
        // Next to a voice, a television in the background counts as silence.
        let voice = sorted[recent.count * 9 / 10]
        silence = loudness > max(floor * 2.2, 0.0025, voice * 0.2) ? 0 : silence + Self.frameSeconds
        let tooLong = length >= Self.longest
        guard silence >= endSilence || tooLong else { return .none }
        // A fan or music that started meanwhile never falls silent. Take its quiet moments as the new floor.
        if tooLong { floor = sorted[recent.count / 5] }
        close()
        return .ended
    }

    static func loudness(_ frame: [Int16]) -> Float {
        guard !frame.isEmpty else { return 0 }
        let sum = frame.reduce(Float(0)) { $0 + (Float($1) / 32768) * (Float($1) / 32768) }
        return (sum / Float(frame.count)).squareRoot()
    }
}
