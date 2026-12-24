import AVFoundation
import JarvisCore

/// Delivers microphone sound as 20 ms frames of 16 kHz mono, which is what the recogniser takes.
nonisolated final class Microphone: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let received = Counter()
    private var guardian: Task<Void, Never>?
    private var inputChange: AudioDevice.InputChange?
    private let stopping = NSLock()
    private var isStopped = false

    /// Starts listening. Good for once: after `stop`, make another one. The stream ends when `stop` is called or when no more sound arrives, for example
    /// because the microphone was unplugged. The engine's own word on that isn't reliable: it reports a
    /// change when a device is merely chosen, and can claim to be running while it delivers nothing.
    func start(deviceUID: String?, gain: Float = 1) throws -> AsyncStream<[Int16]> {
        let input = engine.inputNode
        // Left to itself the engine listens through a device made of the default microphone and the default
        // output, which keeps Bluetooth headphones running all day.
        let chosen = deviceUID.flatMap(AudioDevice.input(uid:))
        if let device = chosen ?? AudioDevice.defaultInput { try input.auAudioUnit.setDeviceID(device.id) }
        // The hardware's own format. `outputFormat` still describes the previous device after choosing another,
        // and a tap with the wrong format silently delivers nothing.
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw InputError(errorDescription: "Mikrofon bulunamadı. Sistem Ayarları > Ses > Giriş bölümünden bir mikrofon seç.")
        }
        let (stream, continuation) = AsyncStream<[Int16]>.makeStream(bufferingPolicy: .bufferingNewest(500))
        if chosen == nil { inputChange = AudioDevice.InputChange { continuation.finish() } }
        let framer = Framer(inputRate: format.sampleRate)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [received] buffer, _ in
            received.add()
            // Only the first channel: microphone arrays report several, and mixing them can cancel the voice out.
            guard let samples = buffer.floatChannelData?[0] else { return }
            for frame in framer.add(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)), stride: buffer.stride, gain: gain) {
                continuation.yield(frame)
            }
        }
        engine.prepare()
        try engine.start()
        guardian = Task { [received] in
            var last = -1
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                let now = received.value
                if now == last { break }
                last = now
            }
            continuation.finish()
        }
        return stream
    }

    /// May be called from anywhere, and more than once.
    func stop() {
        guard stopping.withLock({ defer { isStopped = true }; return !isStopped }) else { return }
        guardian?.cancel()
        inputChange = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Resamples to 16 kHz and cuts the result into frames. Used by one audio thread at a time.
nonisolated final class Framer: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let source: AVAudioFormat
    private let target: AVAudioFormat
    private var rest: [Int16] = []

    init(inputRate: Double) {
        source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false)!
        target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(VoiceGate.sampleRate), channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: source, to: target)!
    }

    func add(_ samples: UnsafeBufferPointer<Float>, stride: Int = 1, gain: Float = 1) -> [[Int16]] {
        let count = samples.count
        guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count)),
            let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(count) * target.sampleRate / source.sampleRate) + 64)
        else { return [] }
        input.frameLength = AVAudioFrameCount(count)
        for index in 0..<count { input.floatChannelData![0][index] = samples.baseAddress![index * stride] * gain }
        nonisolated(unsafe) var isTaken = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            status.pointee = isTaken ? .noDataNow : .haveData
            defer { isTaken = true }
            return isTaken ? nil : input
        }
        rest += UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength))
        var frames: [[Int16]] = []
        while rest.count >= VoiceGate.frameLength {
            frames.append(Array(rest.prefix(VoiceGate.frameLength)))
            rest.removeFirst(VoiceGate.frameLength)
        }
        return frames
    }
}
