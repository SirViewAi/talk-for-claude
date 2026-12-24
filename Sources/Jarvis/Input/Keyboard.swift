import AppKit
import Carbon.HIToolbox
import JarvisCore

/// Which key makes which character on the user's current keyboard layout.
struct KeyboardLayout {
    struct Stroke: Equatable {
        let code: UInt16
        let modifiers: Modifiers
    }

    private var plain: [Character: Stroke] = [:]
    /// Some layouts rearrange themselves while Command is held, and shortcuts go by those letters.
    private var command: [Character: Stroke] = [:]

    static var current: KeyboardLayout {
        var layout = KeyboardLayout()
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
            let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return layout }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        let keypad: ClosedRange<UInt16> = 65...92
        let codes = (0..<UInt16(128)).filter { !keypad.contains($0) }
        data.withUnsafeBytes { bytes in
            guard let table = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for modifiers in [Modifiers(), .shift] {
                for code in codes {
                    let shift = modifiers.contains(.shift) ? UInt32(shiftKey >> 8) : 0
                    if let character = translate(table, code, shift), layout.plain[character] == nil {
                        layout.plain[character] = Stroke(code: code, modifiers: modifiers)
                    }
                    if let character = translate(table, code, shift | UInt32(cmdKey >> 8)), layout.command[character] == nil {
                        layout.command[character] = Stroke(code: code, modifiers: modifiers)
                    }
                }
            }
        }
        return layout
    }

    private static func translate(_ table: UnsafePointer<UCKeyboardLayout>, _ code: UInt16, _ modifiers: UInt32) -> Character? {
        var deadKeys: UInt32 = 0
        var length = 0
        var units = [UniChar](repeating: 0, count: 4)
        let status = UCKeyTranslate(
            table, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, units.count, &length, &units)
        guard status == noErr, length > 0 else { return nil }
        let text = String(utf16CodeUnits: units, count: length)
        guard text.count == 1, let character = text.first, !character.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        return character
    }

    func stroke(for character: Character, withCommand: Bool = false) -> Stroke? {
        let table = withCommand ? command : plain
        return table[character] ?? Character(character.lowercased()).asStroke(in: table)
    }
}

extension KeyboardLayout {
    private final class Probe: NSObject {
        var isHit = false
        @objc func hit() { isHit = true }
    }

    /// Menus move shortcuts with punctuation to where they are easy to reach on each keyboard: on a Turkish one
    /// the shortcut for "," is on the Ö key. Only AppKit knows where, so this tries the keys on a menu of our own.
    static func menuStroke(for character: Character, with modifiers: Modifiers) -> Stroke? {
        let probe = Probe()
        let item = NSMenuItem(title: "", action: #selector(Probe.hit), keyEquivalent: String(character))
        item.target = probe
        item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: UInt(modifiers.flags.rawValue))
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item)
        for extra in [Modifiers(), .shift] {
            for code in UInt16(0)...50 {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) else { return nil }
                event.flags = modifiers.union(extra).flags
                if let event = NSEvent(cgEvent: event) { menu.performKeyEquivalent(with: event) }
                if probe.isHit { return Stroke(code: code, modifiers: extra) }
            }
        }
        return nil
    }
}

extension Character {
    fileprivate func asStroke(in table: [Character: KeyboardLayout.Stroke]) -> KeyboardLayout.Stroke? { table[self] }
}

final class Keyboard {
    private let source = CGEventSource.marked()
    private var held: [(code: UInt16, flags: CGEventFlags)] = []

    private static let modifierKeys: [(Modifiers, UInt16)] = [(.function, 63), (.control, 59), (.option, 58), (.shift, 56), (.command, 55)]
    /// Arrows, Home, End, Page Up/Down, forward delete and the F keys report these flags on real keyboards,
    /// and system shortcuts such as "control + right arrow" don't work without them.
    private static let arrowCodes: Set<UInt16> = [123, 124, 125, 126]
    private static let functionCodes: Set<UInt16> = [115, 116, 117, 119, 121, 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]

    private func post(_ code: UInt16, down: Bool, flags: CGEventFlags, text: String? = nil, isRepeat: Bool = false) throws {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
            throw InputError(errorDescription: "The system refused the keyboard event.")
        }
        event.flags = flags
        if code == 53 { HotKey.ownEscape = .now }
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        if isRepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.post(tap: .cghidEventTap)
    }

    /// Types text into whatever has the keyboard focus. `check` runs every few characters and can stop it
    /// by throwing; it's told when a Tab or Return may just have moved the focus somewhere else.
    func type(_ text: String, check: (_ movedFocus: Bool) throws -> Void = { _ in }) async throws {
        let layout = KeyboardLayout.current
        let characters = Array(text.replacingOccurrences(of: "\r\n", with: "\n"))
        for (index, character) in characters.enumerated() {
            try Task.checkCancellation()
            if index % 8 == 0 { try check(false) }
            switch character {
            case "\n", "\r", "\t":
                try await tap(character == "\t" ? 48 : 36, flags: [])
                try await Task.sleep(for: .milliseconds(40))
                // After the last one it's fine for another app to come forward.
                if index + 1 < characters.count { try check(true) }
            default:
                // The character itself goes along with the event, so it comes out right on any layout.
                // The matching key code is for the few programs that only look at codes.
                let stroke = layout.stroke(for: character)
                let string = String(character)
                try post(stroke?.code ?? 0, down: true, flags: stroke?.modifiers.flags ?? [], text: string)
                try post(stroke?.code ?? 0, down: false, flags: stroke?.modifiers.flags ?? [], text: string)
                try await Task.sleep(for: .milliseconds(6))
            }
        }
    }

    private func tap(_ code: UInt16, flags: CGEventFlags) async throws {
        try post(code, down: true, flags: flags)
        try? await Task.sleep(for: .milliseconds(12))
        try post(code, down: false, flags: flags)
        try await Task.sleep(for: .milliseconds(12))
    }

    /// `check` runs before every press and can stop it by throwing.
    func press(_ combo: KeyCombo, times: Int = 1, check: () throws -> Void = {}) async throws {
        if case .media(let key) = combo.key {
            for _ in 0..<times { try await tapMedia(key) }
            return
        }
        try await withKeys(of: combo) { code, flags in
            guard let code else { return }
            for _ in 0..<times {
                try Task.checkCancellation()
                try check()
                try await self.tap(code, flags: flags)
            }
        }
    }

    /// Holds a combination down, repeating the key the way a real keyboard does.
    func hold(_ combo: KeyCombo, seconds: Double, check: () throws -> Void = {}) async throws {
        try await withKeys(of: combo) { code, flags in
            let end = ContinuousClock.now + .seconds(seconds)
            guard let code else { return try await Task.sleep(until: end) }
            try Task.checkCancellation()
            try self.post(code, down: true, flags: flags)
            self.held.append((code, flags))
            defer { self.release(code) }
            try await Task.sleep(until: min(end, .now + .milliseconds(400)))
            while ContinuousClock.now < end {
                try check()
                try self.post(code, down: true, flags: flags, isRepeat: true)
                try await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    /// Presses the modifiers, runs `body` with the main key, and always lets go again.
    private func withKeys(of combo: KeyCombo, _ body: (UInt16?, CGEventFlags) async throws -> Void) async throws {
        var modifiers = combo.modifiers
        var code: UInt16?
        switch combo.key {
        case .code(let fixed): code = fixed
        case .character(let character):
            let isInMenu = modifiers.contains(.command) && !character.isLetter && !character.isNumber
            guard let stroke = (isInMenu ? KeyboardLayout.menuStroke(for: character, with: modifiers) : nil)
                ?? KeyboardLayout.current.stroke(for: character, withCommand: modifiers.contains(.command))
            else {
                throw InputError(errorDescription: "The current keyboard layout has no key for \(character). Use the type action for text.")
            }
            code = stroke.code
            modifiers.formUnion(stroke.modifiers)
        case .media, nil: break
        }

        try Task.checkCancellation()
        var flags: CGEventFlags = []
        defer { for key in held.reversed() { release(key.code) } }
        for (modifier, key) in Self.modifierKeys where modifiers.contains(modifier) {
            flags.insert(modifier.flags)
            try post(key, down: true, flags: flags)
            held.append((key, modifier.flags))
            try await Task.sleep(for: .milliseconds(8))
        }
        if let code {
            if Self.arrowCodes.contains(code) { flags.formUnion([.maskSecondaryFn, .maskNumericPad]) }
            if Self.functionCodes.contains(code) { flags.insert(.maskSecondaryFn) }
        }
        try await body(code, flags)
    }

    private func release(_ code: UInt16) {
        guard let index = held.lastIndex(where: { $0.code == code }) else { return }
        held.remove(at: index)
        let remaining = held.reduce(into: CGEventFlags()) { $0.formUnion($1.flags) }
        try? post(code, down: false, flags: remaining)
    }

    private func tapMedia(_ key: Int32) async throws {
        for (state, flags) in [(0xA, 0xA00), (0xB, 0xB00)] {
            let event = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)), timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8, data1: Int(key) << 16 | state << 8, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Lets go of anything still held, for when an action is cut short.
    func releaseAll() { for key in held.reversed() { release(key.code) } }
}
