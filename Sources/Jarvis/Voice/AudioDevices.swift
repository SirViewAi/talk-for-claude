import AudioToolbox
import CoreAudio

/// The sound devices connected to this Mac.
nonisolated struct AudioDevice: Identifiable, Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String

    static var inputs: [AudioDevice] { all(kAudioDevicePropertyScopeInput) }

    static func input(uid: String) -> AudioDevice? { inputs.first { $0.uid == uid } }
    static func output(uid: String) -> AudioDevice? { all(kAudioDevicePropertyScopeOutput).first { $0.uid == uid } }

    static var defaultOutput: AudioDevice? { system(kAudioHardwarePropertyDefaultOutputDevice) }
    static var defaultInput: AudioDevice? { system(kAudioHardwarePropertyDefaultInputDevice) }

    private static func system(_ selector: AudioObjectPropertySelector) -> AudioDevice? {
        var id = AudioDeviceID(0)
        guard read(AudioObjectID(kAudioObjectSystemObject), selector, into: &id) else { return nil }
        return make(id)
    }

    /// Runs `body` once the system's microphone is another one. Lives as long as the result does.
    final class InputChange: @unchecked Sendable {
        private var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        private let block: AudioObjectPropertyListenerBlock

        init(_ body: @escaping @Sendable () -> Void) {
            block = { _, _ in body() }
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .global(), block)
        }

        deinit { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .global(), block) }
    }

    /// Whether the microphone can hear what this device plays. Unknown devices count as speakers: taking
    /// headphones for speakers costs a little convenience, the reverse makes the assistant answer itself.
    var reachesMicrophone: Bool {
        let lowered = name.lowercased()
        if ["speaker", "hoparlör", "soundbar", "boom", "homepod", "soundcore motion"].contains(where: lowered.contains) { return true }
        if ["airpods", "buds", "headphone", "headset", "kulak", "earphone"].contains(where: lowered.contains) { return false }
        var transport: UInt32 = 0
        _ = Self.read(id, kAudioDevicePropertyTransportType, into: &transport)
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeVirtual:
            return false
        case kAudioDeviceTransportTypeBuiltIn:
            var source: UInt32 = 0
            _ = Self.read(id, kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput, into: &source)
            return source != 0x6864_706E  // 'hdpn', the headphone socket
        default:
            return true
        }
    }

    private static func all(_ scope: AudioObjectPropertyScope) -> [AudioDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr && size > 0
        }.compactMap(make)
    }

    private static func make(_ id: AudioDeviceID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
        return AudioDevice(id: id, uid: uid, name: name)
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        guard read(id, selector, into: &value) else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func read<T>(
        _ id: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        into value: inout T
    ) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) == noErr }
    }
}
