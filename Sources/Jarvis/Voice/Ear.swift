import AVFoundation
import JarvisCore
import Speech

/// Turns sound into sentences. Recognition runs on this Mac; nothing the microphone hears is uploaded.
///
/// Every sentence gets a recognition session of its own. One endless session missed short words such as
/// "dur" and took two seconds to settle; separate ones catch them in a tenth of that.
actor Ear {
    enum Event: Sendable {
        case level(Float)
        /// The beginning of a sentence that started at `since`.
        case partial(String, since: ContinuousClock.Instant)
        /// `held` tells whether the talk key was down for it.
        case heard(Attention.Heard, held: Bool, since: ContinuousClock.Instant)
        /// A sound that turned out not to be words.
        case nothing
        /// The recogniser itself failed, for example because its language is no longer installed.
        case failed(String)
    }

    private struct Utterance {
        let input: AsyncStream<AnalyzerInput>.Continuation
        let work: Task<Void, Never>
    }

    private let locale: Locale
    private let vocabulary: [String]
    private let handler: @Sendable (Event) -> Void
    private var gate: VoiceGate
    private var isHeld = false
    /// What was said just before the gate opened, so the first syllable isn't lost.
    private var preRoll: [[Int16]] = []
    private var current: Utterance?
    private var frameCount = 0

    private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(VoiceGate.sampleRate), channels: 1, interleaved: true)!

    /// `vocabulary` lists names the recogniser should expect, such as those of the installed apps.
    init(locale: Locale, endSilence: Double, vocabulary: [String] = [], handler: @escaping @Sendable (Event) -> Void) {
        self.locale = locale
        self.vocabulary = vocabulary
        self.handler = handler
        gate = VoiceGate(endSilence: endSilence)
    }

    /// Downloads the language if this Mac doesn't have it yet, which can take minutes.
    static func prepare(_ locale: Locale, onDownload: @MainActor @Sendable () -> Void = {}) async throws {
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            throw InputError(errorDescription: "Bu Mac \(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier) konuşmayı tanıyamıyor.")
        }
        let module = DictationTranscriber(locale: supported, preset: .progressiveShortDictation)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            await onDownload()
            try await request.downloadAndInstall()
        }
    }

    /// The talk key: while it's down everything counts as speech, and letting go ends the sentence.
    func hold(_ down: Bool) {
        guard down != isHeld else { return }
        isHeld = down
        if down {
            // Some noise may already have started a sentence. What is said into the key is a new one.
            end()
            begin()
        } else {
            gate.close()
            end()
        }
    }

    /// What comes from now on is a sentence of its own. For when our own voice has just stopped: whatever was
    /// picked up until now has it in it, and the answer to it may follow at once.
    func startAfresh() {
        guard !isHeld else { return }
        end()
        gate.close()
        preRoll = []
    }

    /// Listens until the sound ends.
    func run(_ sound: AsyncStream<[Int16]>) async {
        for await frame in sound { process(frame) }
        end()
        // Otherwise the first sentence from the next microphone wouldn't count as a new one.
        gate.close()
    }

    func process(_ frame: [Int16]) {
        let change = gate.process(frame)
        frameCount += 1
        if frameCount % 2 == 0 { handler(.level(gate.level)) }
        if current == nil {
            preRoll.append(frame)
            if preRoll.count > 22 { preRoll.removeFirst() }
        } else {
            feed(frame)
        }
        switch change {
        case .began: if current == nil { begin() }
        case .ended: if !isHeld { end() }
        case .none: break
        }
    }

    private func begin() {
        let since = ContinuousClock.now
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        current = Utterance(input: continuation, work: Task { [locale, vocabulary, handler, isHeld] in
            do {
                let heard = try await Self.recognise(stream, locale: locale, vocabulary: vocabulary) { handler(.partial($0, since: since)) }
                handler(heard.map { .heard($0, held: isHeld, since: since) } ?? .nothing)
            } catch { handler(.failed("\(error)")) }
        })
        preRoll.forEach(feed)
        preRoll = []
    }

    private func feed(_ frame: [Int16]) {
        guard let current, let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(frame.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(frame.count)
        frame.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: frame.count) }
        current.input.yield(AnalyzerInput(buffer: buffer))
    }

    private func end() {
        current?.input.finish()
        current = nil
    }

    /// Nil when there were no words in it.
    private static func recognise(
        _ sound: AsyncStream<AnalyzerInput>, locale: Locale, vocabulary: [String], onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> Attention.Heard? {
        let transcriber = DictationTranscriber(
            locale: locale, contentHints: [.shortForm], transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .alternativeTranscriptions], attributeOptions: [.transcriptionConfidence])
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        let context = AnalysisContext()
        context.contextualStrings[.general] = ["Jarvis", "Hey Jarvis", "Jarvis dur", "dur", "durdur"] + vocabulary
        try await analyzer.setContext(context)

        let reading = Task { () -> Attention.Heard? in
            // Later results replace earlier ones for the same stretch of sound.
            var pieces: [(start: Double, end: Double, result: DictationTranscriber.Result)] = []
            for try await result in transcriber.results {
                let (start, end) = (result.range.start.seconds, result.range.end.seconds)
                pieces.removeAll { $0.start < end - 0.01 && $0.end > start + 0.01 }
                pieces.append((start, end, result))
                pieces.sort { $0.start < $1.start }
                onPartial(Self.join(pieces.map { String($0.result.text.characters) }))
            }
            let text = Self.join(pieces.map { String($0.result.text.characters) })
            guard !text.isEmpty else { return nil }
            let confidences = pieces.flatMap { $0.result.text.runs.compactMap(\.transcriptionConfidence) }
            return Attention.Heard(
                text,
                alternatives: pieces.count == 1 ? pieces[0].result.alternatives.map { Self.join([String($0.characters)]) } : [],
                confidence: confidences.isEmpty ? 1 : confidences.reduce(0, +) / Double(confidences.count))
        }
        if let last = try await analyzer.analyzeSequence(sound) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            // There was no sound at all, and then the results never come to an end by themselves.
            await analyzer.cancelAndFinishNow()
            reading.cancel()
            return nil
        }
        return try await reading.value
    }

    private static func join(_ pieces: [String]) -> String {
        pieces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
