import AVFoundation
import JarvisCore

/// Speaks sentences one after another, starting on the first while later ones are still being written.
///
/// Speech is rendered to sound here and played through our own engine, so it can be cut off instantly
/// and its loudness can move the drop on screen.
final class Speaker: NSObject {
    /// A sentence has just become audible.
    var onSentence: ((String) -> Void)?
    /// Everything has been said, or the rest was cut off.
    var onIdle: ((_ wasCutOff: Bool) -> Void)?
    var onLevel: ((Float) -> Void)?

    var voiceID: String?
    var rate: Float = 0.5
    var language = "tr-TR"
    var outputUID: String?

    private struct Sentence {
        let id: Int
        let text: String
        var buffersLeft = 0
        var isRendered = false
    }

    private let synthesizer = AVSpeechSynthesizer()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var sentences: [Sentence] = []
    private var renderingID: Int?
    private var renderingUtterance: ObjectIdentifier?
    private var samples: [Float] = []
    private var nextID = 0
    /// Goes up with every stop, so sound that arrives late from before it is dropped.
    private var generation = 0
    /// What was said, and when it was over.
    private var history: [(text: String, end: ContinuousClock.Instant?)] = []
    private var rest: Task<Void, Never>?
    private var guardian: Task<Void, Never>?
    /// Goes up with every piece of sound that has really been played.
    private var progress = 0
    private var restarts = 0

    var isSpeaking: Bool { !sentences.isEmpty }

    /// What could be heard of us since then.
    func words(since moment: ContinuousClock.Instant) -> String {
        history.filter { $0.end.map { $0 > moment } ?? true }.map(\.text).joined(separator: " ")
    }

    /// The device we are heard through.
    var output: AudioDevice? { outputUID.flatMap(AudioDevice.output(uid:)) ?? AudioDevice.defaultOutput }

    override init() {
        super.init()
        synthesizer.delegate = self
        engine.attach(player)
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.outputChanged() }
        }
    }

    /// The first sentence takes most of a second because the voice has to load. Get that over with.
    func warmUp() {
        let utterance = AVSpeechUtterance(string: "a")
        utterance.voice = voice
        synthesizer.write(utterance) { _ in }
    }

    private var voice: AVSpeechSynthesisVoice? {
        voiceID.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? Self.voices(for: language).first
    }

    /// Best first.
    static func voices(for language: String) -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.prefix(2) == language.prefix(2) && !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }

    func say(_ text: String) {
        rest?.cancel()
        sentences.append(Sentence(id: nextID, text: text))
        nextID += 1
        if sentences.count == 1 {
            restarts = 0
            announce()
            keepWatch()
        }
        renderNext()
    }

    func stop() {
        generation += 1
        synthesizer.stopSpeaking(at: .immediate)
        player.stop()
        let wasSpeaking = isSpeaking
        sentences = []
        renderingID = nil
        renderingUtterance = nil
        samples = []
        if wasSpeaking { finish(wasCutOff: true) }
    }

    private func announce() {
        guard let first = sentences.first else { return }
        endLast()
        history.append((first.text, nil))
        onSentence?(first.text)
    }

    private func endLast() {
        if let last = history.indices.last, history[last].end == nil { history[last].end = .now }
        history.removeAll { $0.end.map { $0.duration(to: .now) > .seconds(60) } ?? false }
    }

    private func finish(wasCutOff: Bool = false) {
        endLast()
        guardian?.cancel()
        onLevel?(0)
        onIdle?(wasCutOff)
        // Let go of the sound device after a while, so headphones can sleep.
        rest = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { self?.engine.stop() }
        }
    }

    // MARK: Rendering

    private func renderNext() {
        guard renderingID == nil, let next = sentences.first(where: { !$0.isRendered }) else { return }
        renderingID = next.id
        let utterance = AVSpeechUtterance(string: next.text)
        utterance.voice = voice
        utterance.rate = rate
        renderingUtterance = ObjectIdentifier(utterance)
        let generation = generation
        synthesizer.write(utterance) { @Sendable [weak self] buffer in
            guard let (samples, sampleRate) = Self.samples(of: buffer) else { return }
            // In order with the end of the sentence, which is reported the same way.
            DispatchQueue.main.async { self?.receive(samples, sampleRate, generation) }
        }
    }

    nonisolated private static func samples(of buffer: AVAudioBuffer) -> ([Float], Double)? {
        guard let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return nil }
        let count = Int(buffer.frameLength)
        if let data = buffer.floatChannelData { return (Array(UnsafeBufferPointer(start: data[0], count: count)), buffer.format.sampleRate) }
        if let data = buffer.int16ChannelData { return (UnsafeBufferPointer(start: data[0], count: count).map { Float($0) / 32768 }, buffer.format.sampleRate) }
        return nil
    }

    private func receive(_ new: [Float], _ sampleRate: Double, _ generation: Int) {
        guard generation == self.generation else { return }
        if format?.sampleRate != sampleRate { connect(at: sampleRate) }
        samples += new
        if Double(samples.count) >= sampleRate * 0.12 { schedule() }
    }

    private func rendered(_ utterance: ObjectIdentifier) {
        // The end of the warm-up, or of a sentence that was cut off, says nothing about the current one.
        guard utterance == renderingUtterance, let id = renderingID else { return }
        schedule()
        renderingID = nil
        if let index = sentences.firstIndex(where: { $0.id == id }) {
            sentences[index].isRendered = true
            if sentences[index].buffersLeft == 0 { advance() }
        }
        renderNext()
    }

    // MARK: Playing

    private func connect(at sampleRate: Double) {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        self.format = format
        engine.stop()
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable [weak self] buffer, _ in
            guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let sum = UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)).reduce(Float(0)) { $0 + $1 * $1 }
            let level = min((sum / Float(buffer.frameLength)).squareRoot() * 5, 1)
            DispatchQueue.main.async { self?.report(level) }
        }
    }

    private func report(_ level: Float) { if isSpeaking { onLevel?(level) } }

    private func start() -> Bool {
        if !engine.isRunning {
            if let outputUID, let device = AudioDevice.output(uid: outputUID) { try? engine.outputNode.auAudioUnit.setDeviceID(device.id) }
            engine.prepare()
            guard (try? engine.start()) != nil else { return false }
        }
        if !player.isPlaying { player.play() }
        return true
    }

    private func schedule() {
        guard !samples.isEmpty, let format, let id = renderingID, let index = sentences.firstIndex(where: { $0.id == id }),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        samples = []
        // Counted even if the sound can't start: then the sentence stays, and `keepWatch` tries again.
        sentences[index].buffersLeft += 1
        guard start() else { return }
        let generation = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            DispatchQueue.main.async { self?.played(id, generation) }
        }
    }

    private func played(_ id: Int, _ generation: Int) {
        // An engine that stops because its device has gone reports everything it still had as played.
        guard generation == self.generation, engine.isRunning, let index = sentences.firstIndex(where: { $0.id == id }) else { return }
        progress += 1
        sentences[index].buffersLeft -= 1
        if sentences[index].buffersLeft == 0 && sentences[index].isRendered { advance() }
    }

    /// Drops sentences that have been heard and moves on to the next.
    private func advance() {
        while let first = sentences.first, first.isRendered, first.buffersLeft == 0 {
            sentences.removeFirst()
            if sentences.isEmpty { finish() } else { announce() }
        }
    }

    /// After headphones come or go, or a device is chosen, the engine can claim to be running while no
    /// sound moves. So this goes by what has been played, not by what the engine says.
    private func outputChanged() {
        guard isSpeaking else { return }
        let (before, generation) = (progress, generation)
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if generation == self.generation, before == progress { startAgain() }
        }
    }

    private func keepWatch() {
        guardian?.cancel()
        guardian = Task { [weak self] in
            var last = -1
            while !Task.isCancelled {
                // Bluetooth headphones can take a second to wake up.
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, isSpeaking else { return }
                if progress == last { startAgain() }
                last = progress
            }
        }
    }

    /// Builds the sound path anew and repeats the sentences that weren't finished.
    private func startAgain() {
        let unfinished = sentences.map(\.text)
        guard !unfinished.isEmpty else { return }
        restarts += 1
        generation += 1
        player.stop()
        engine.stop()
        sentences = []
        renderingID = nil
        renderingUtterance = nil
        samples = []
        // Without any working output the words are still on the screen.
        guard restarts <= 3 else {
            Log.note("no sound output")
            return finish()
        }
        for text in unfinished {
            sentences.append(Sentence(id: nextID, text: text))
            nextID += 1
        }
        renderNext()
    }
}

extension Speaker: AVSpeechSynthesizerDelegate {
    // This macOS version never sends the empty buffer that is documented to mark the end of the speech.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finished = ObjectIdentifier(utterance)
        DispatchQueue.main.async { self.rendered(finished) }
    }
}
