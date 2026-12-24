import Foundation
import Testing

@testable import JarvisCore

@Suite struct VoiceGateTests {
    /// A tone of the given loudness, in 20 ms frames.
    private func sound(_ loudness: Double, seconds: Double) -> [[Int16]] {
        (0..<Int(seconds * 50)).map { frame in
            (0..<VoiceGate.frameLength).map { Int16(sin(Double(frame * 320 + $0) * 0.2) * loudness * 1.414 * 32767) }
        }
    }

    private func changes(_ gate: inout VoiceGate, _ frames: [[Int16]]) -> [(VoiceGate.Change, Double)] {
        frames.enumerated().compactMap { index, frame in
            let change = gate.process(frame)
            return change == .none ? nil : (change, Double(index + 1) * 0.02)
        }
    }

    @Test func opensOnSpeechAndClosesAfterAPause() throws {
        var gate = VoiceGate(endSilence: 0.7)
        let found = changes(&gate, sound(0.001, seconds: 1) + sound(0.03, seconds: 1) + sound(0.001, seconds: 1.5))
        #expect(found.map(\.0) == [.began, .ended])
        #expect(abs(found[0].1 - 1.08) < 0.05)
        #expect(abs(found[1].1 - 2.7) < 0.05)
    }

    @Test func keepsAShortPauseInsideTheSentence() {
        var gate = VoiceGate(endSilence: 0.7)
        let found = changes(&gate, sound(0.001, seconds: 1) + sound(0.03, seconds: 0.5) + sound(0.001, seconds: 0.5) + sound(0.03, seconds: 0.5) + sound(0.001, seconds: 1))
        #expect(found.map(\.0) == [.began, .ended])
    }

    @Test func endsNextToATelevision() {
        var gate = VoiceGate(endSilence: 0.7)
        let television = sound(0.006, seconds: 1)
        let found = changes(&gate, sound(0.001, seconds: 1) + television + sound(0.06, seconds: 1.5) + television + television)
        #expect(found.prefix(2).map(\.0) == [.began, .ended])
        #expect(abs(found[1].1 - 4.2) < 0.1)
        // Someone who gets quieter towards the end isn't cut off.
        gate = VoiceGate(endSilence: 0.7)
        #expect(changes(&gate, sound(0.001, seconds: 1) + sound(0.06, seconds: 1) + sound(0.015, seconds: 2)).map(\.0) == [.began])
    }

    @Test func staysShutForSilenceNoiseAndClicks() {
        var gate = VoiceGate()
        #expect(changes(&gate, sound(0, seconds: 2) + sound(0.002, seconds: 5)).isEmpty)
        // A key press is loud, but over in 40 ms.
        #expect(changes(&gate, sound(0.05, seconds: 0.04) + sound(0.001, seconds: 1)).isEmpty)
    }

    @Test func hearsAQuietVoice() {
        var gate = VoiceGate()
        #expect(changes(&gate, sound(0.0008, seconds: 1) + sound(0.006, seconds: 0.5)).first?.0 == .began)
    }

    @Test func getsUsedToASoundThatNeverStops() {
        var gate = VoiceGate()
        let found = changes(&gate, sound(0.001, seconds: 1) + sound(0.02, seconds: 70))
        #expect(found.map(\.0) == [.began, .ended])
        // And still hears someone over it.
        #expect(changes(&gate, sound(0.12, seconds: 0.5)).first?.0 == .began)
    }
}
