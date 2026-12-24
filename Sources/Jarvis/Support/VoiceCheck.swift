#if DEBUG
import AVFoundation
import JarvisCore

/// Tries hearing and speaking without making a sound: synthesised speech goes straight to the recogniser.
enum VoiceCheck {
    private static let synthesizer = AVSpeechSynthesizer()

    @MainActor private final class Collector: NSObject, AVSpeechSynthesizerDelegate {
        var samples: [Float] = []
        var sampleRate = 22050.0
        var done: CheckedContinuation<Void, Never>?

        nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            DispatchQueue.main.async { self.done?.resume(); self.done = nil }
        }
    }

    /// Spoken text as microphone frames, with a second of faint room noise around it.
    static func frames(saying text: String, rate: Float = 0.5) async -> [[Int16]] {
        let collector = Collector()
        synthesizer.delegate = collector
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Speaker.voices(for: "tr-TR").first
        utterance.rate = rate
        await withCheckedContinuation { continuation in
            collector.done = continuation
            synthesizer.write(utterance) { @Sendable buffer in
                guard let buffer = buffer as? AVAudioPCMBuffer, let data = buffer.floatChannelData else { return }
                let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
                let rate = buffer.format.sampleRate
                DispatchQueue.main.async { collector.samples += samples; collector.sampleRate = rate }
            }
        }
        let quiet = { (seconds: Double) in (0..<Int(seconds * collector.sampleRate)).map { _ in Float.random(in: -0.0008...0.0008) } }
        let sound = quiet(0.8) + collector.samples.map { $0 * 0.4 + Float.random(in: -0.0008...0.0008) } + quiet(1.2)
        return Framer(inputRate: collector.sampleRate).run(sound)
    }

    static func run() async -> Int {
        print("Duyma ve anlama (ses çıkarmadan)")
        var failures = 0
        let idle = Attention.Situation(mode: .wakeWord)
        let conversing = Attention.Situation(mode: .wakeWord, isConversing: true)
        let speaking = Attention.Situation(mode: .wakeWord, activity: .speaking)
        let acting = Attention.Situation(mode: .wakeWord, activity: .acting)
        let cases: [(String, Attention.Situation, String, (Attention.Decision) -> Bool)] = [
            ("Jarvis, Safari'yi aç.", idle, "istek", { if case .command(let c) = $0 { c.lowercased().contains("safari") } else { false } }),
            ("Jarvis!", idle, "dinlemeye geç", { $0 == .listen }),
            ("Bugün hava çok güzel.", idle, "yok say", { $0 == .ignore }),
            ("Servis saat kaçta geliyor?", idle, "yok say", { $0 == .ignore }),
            ("Dur.", speaking, "dur", { $0 == .stop }),
            ("Jarvis dur.", acting, "dur ya da dinle", { $0 == .stop || $0 == .listen }),
            ("Yeter artık.", acting, "dur", { $0 == .stop }),
            ("Evet.", conversing, "istek", { $0 == .command("Evet") || $0 == .command("Evet.") }),
            ("Hayır, öbür ekrana taşı.", conversing, "istek", { if case .command(let c) = $0 { c.lowercased().contains("ekrana") } else { false } }),
        ]
        for (text, situation, expected, isRight) in cases {
            let sound = await frames(saying: text)
            let (stream, continuation) = AsyncStream<(Attention.Heard?, ContinuousClock.Instant)>.makeStream()
            let ear = Ear(locale: Locale(identifier: "tr-TR"), endSilence: 0.75) { event in
                switch event {
                case .heard(let heard, _, _): continuation.yield((heard, .now))
                case .nothing: continuation.yield((nil, .now))
                default: break
                }
            }
            for frame in sound { await ear.process(frame) }
            let fed = ContinuousClock.now
            let timeout = Task { try await Task.sleep(for: .seconds(4)); continuation.finish() }
            var results = stream.makeAsyncIterator()
            let first = await results.next()
            timeout.cancel()
            let heard = first?.0
            let decision = heard.map { Attention.decide($0, in: situation) } ?? .ignore
            let ok = isRight(decision)
            if !ok { failures += 1 }
            let delay = first.map { fed.duration(to: $0.1).formatted(.units(allowed: [.milliseconds])) } ?? "—"
            print(ok ? "  ✓" : "  ✗", "\"\(text)\" → \"\(heard?.text ?? "")\" (\(String(format: "%.2f", heard?.confidence ?? 0)), \(delay)) → \(decision); beklenen: \(expected)")
        }
        return failures
    }
}

/// Speaks into a virtual sound device and listens to it at the other end, so the whole path is tried without a sound.
extension VoiceCheck {
    static func runSpeaker() async -> Int {
        guard let loop = AudioDevice.inputs.first(where: { $0.name.contains("BlackHole") }) else {
            print("  ✗ Konuşma denenemedi: sanal ses aygıtı (BlackHole) yok")
            return 1
        }
        print("Konuşma (sanal aygıt üzerinden)")
        var failures = 0
        func report(_ ok: Bool, _ text: String) {
            if !ok { failures += 1 }
            print(ok ? "  ✓" : "  ✗", text)
        }
        let speaker = Speaker()
        speaker.outputUID = loop.uid
        speaker.warmUp()
        var announced: [String] = [], idles = 0, loudest: Float = 0
        speaker.onSentence = { announced.append($0) }
        speaker.onIdle = { _ in idles += 1 }
        speaker.onLevel = { loudest = max(loudest, $0) }

        let microphone = Microphone()
        let heard = Transcript()
        let ear = Ear(locale: Locale(identifier: "tr-TR"), endSilence: 0.6) { if case .heard(let what, _, _) = $0 { heard.add(what.text) } }
        // The virtual device's own volume may be turned down. Making up for it here leaves the user's setting alone.
        guard let sound = try? microphone.start(deviceUID: loop.uid, gain: 1000) else { report(false, "sanal aygıt dinlenemedi"); return failures }
        let listening = Task { await ear.run(sound) }

        func untilQuiet(_ seconds: Double) async -> Bool {
            let end = ContinuousClock.now + .seconds(seconds)
            while speaker.isSpeaking, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
            return !speaker.isSpeaking
        }
        speaker.say("Safari'yi açtım.")
        speaker.say("Şimdi hava durumuna bakıyorum.")
        report(await untilQuiet(12), "iki cümle söylendi ve bitti")
        try? await Task.sleep(for: .milliseconds(1100))
        report(announced.count == 2 && idles == 1, "cümleler bir kez duyuruldu (\(announced.count)), bitiş bir kez bildirildi (\(idles))")
        report(heard.text.lowercased().contains("safari") && heard.text.lowercased().contains("hava"), "karşı uçta duyulan: \"\(heard.text)\"")
        report(loudest > 0.05, "ses düzeyi ölçüldü (\(String(format: "%.2f", loudest)))")

        for round in 1...3 {
            speaker.say("Bu uzun cümle yarıda kesilecek çünkü kullanıcı araya girip başka bir şey isteyecek.")
            try? await Task.sleep(for: .milliseconds(round * 350))
            speaker.stop()
            let silent = !speaker.isSpeaking
            speaker.say("Tamam.")
            let done = await untilQuiet(6)
            for _ in 0..<30 where heard.count(of: "tamam") < round { try? await Task.sleep(for: .milliseconds(100)) }
            report(silent && done && heard.count(of: "tamam") == round, "\(round). kesmede hemen sustu, yeni cümle karşı uçta duyuldu")
        }
        microphone.stop()
        listening.cancel()
        return failures
    }

    nonisolated private final class Transcript: @unchecked Sendable {
        private let lock = NSLock()
        private var pieces: [String] = []
        init() {}
        func add(_ text: String) { lock.withLock { pieces.append(text) } }
        var text: String { lock.withLock { pieces.joined(separator: " ") } }
        func count(of word: String) -> Int { text.lowercased(with: Locale(identifier: "tr_TR")).components(separatedBy: word).count - 1 }
    }
}

extension Framer {
    fileprivate func run(_ samples: [Float]) -> [[Int16]] {
        // In small portions, like a real microphone.
        stride(from: 0, to: samples.count, by: 1024).flatMap { start in
            samples[start..<min(start + 1024, samples.count)].withUnsafeBufferPointer { add($0) }
        }
    }
}
#endif
