import Foundation

public struct Modifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = Modifiers(rawValue: 1)
    public static let shift = Modifiers(rawValue: 2)
    public static let option = Modifiers(rawValue: 4)
    public static let control = Modifiers(rawValue: 8)
    public static let function = Modifiers(rawValue: 16)
}

public enum Key: Hashable, Sendable {
    /// A key that is in the same place on every keyboard layout.
    case code(UInt16)
    /// A printed character. Which key makes it depends on the user's layout: "i" is elsewhere on a Turkish one.
    case character(Character)
    /// Volume, brightness and playback keys.
    case media(Int32)
}

/// A key combination as the model writes it, for example `cmd+shift+t`, `Return` or `ctrl+Page_Down`.
public struct KeyCombo: Equatable, Sendable {
    public var modifiers: Modifiers
    public var key: Key?

    public struct Unknown: Error, Equatable {
        public let name: String
    }

    public init(modifiers: Modifiers = [], key: Key? = nil) {
        self.modifiers = modifiers
        self.key = key
    }

    public init(_ text: String) throws {
        self.init()
        var names = text.trimmingCharacters(in: .whitespaces).split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "ctrl++" and "+" mean the plus key itself.
        if names.count >= 2, names.suffix(2).allSatisfy(\.isEmpty) { names.replaceSubrange((names.count - 2)..., with: ["+"]) }
        for name in names.map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if let modifier = Self.modifierNames[name.lowercased()] {
                modifiers.insert(modifier)
            } else if key == nil, let key = Self.key(named: name) {
                self.key = key
            } else {
                throw Unknown(name: name.isEmpty ? text : name)
            }
        }
        if key == nil && modifiers.isEmpty { throw Unknown(name: text) }
        // On its own "Delete" is the forward one, as everywhere else. In a Mac shortcut it's the key that says
        // delete, which others call backspace: cmd+delete moves a file to the Trash.
        if key == .code(117), !modifiers.isDisjoint(with: [.command, .option]), !text.lowercased().contains("forward") { key = .code(51) }
    }

    /// As menus show it, in Turkish: "⌘W tuşlarına", "Return tuşuna".
    public var symbols: String {
        let marks = [(Modifiers.function, "fn "), (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")].filter { modifiers.contains($0.0) }.map(\.1)
        let name = switch key {
        case .character(let character): String(character).uppercased(with: Locale(identifier: "tr_TR"))
        case .code(let code): Self.shownKeys[code] ?? "F tuşu"
        case .media: "ses ve ortam"
        case nil: ""
        }
        return marks.joined() + name + (marks.count + (name.isEmpty ? 0 : 1) > 1 ? " tuşlarına" : " tuşuna")
    }

    private static let shownKeys: [UInt16: String] = [
        36: "Return", 76: "Enter", 48: "Tab", 49: "Boşluk", 51: "Silme", 117: "İleri silme", 53: "Esc", 57: "Büyük harf",
        123: "Sol ok", 124: "Sağ ok", 125: "Aşağı ok", 126: "Yukarı ok", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    private static func key(named name: String) -> Key? {
        let lowered = name.lowercased()
        if let code = codes[lowered] { return .code(code) }
        if let media = mediaKeys[lowered] { return .media(media) }
        if let character = characterNames[lowered] { return .character(character) }
        guard name.count == 1, let character = name.first else { return nil }
        return .character(character)
    }

    private static let modifierNames: [String: Modifiers] = [
        "cmd": .command, "command": .command, "super": .command, "super_l": .command, "super_r": .command,
        "meta": .command, "meta_l": .command, "meta_r": .command, "win": .command, "windows": .command,
        "ctrl": .control, "control": .control, "control_l": .control, "control_r": .control,
        "alt": .option, "alt_l": .option, "alt_r": .option, "option": .option, "opt": .option,
        "shift": .shift, "shift_l": .shift, "shift_r": .shift, "fn": .function,
    ]

    private static let codes: [String: UInt16] = [
        "return": 36, "enter": 36, "kp_enter": 76, "tab": 48, "space": 49,
        "backspace": 51, "delete": 117, "forwarddelete": 117, "escape": 53, "esc": 53, "caps_lock": 57,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "page_up": 116, "pageup": 116, "prior": 116,
        "page_down": 121, "pagedown": 121, "next": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111, "f13": 105, "f14": 107, "f15": 113,
        "f16": 106, "f17": 64, "f18": 79, "f19": 80, "f20": 90,
    ]

    // NX_KEYTYPE_* values from IOKit's ev_keymap.h.
    private static let mediaKeys: [String: Int32] = [
        "volumeup": 0, "volume_up": 0, "xf86audioraisevolume": 0,
        "volumedown": 1, "volume_down": 1, "xf86audiolowervolume": 1,
        "mute": 7, "xf86audiomute": 7,
        "brightnessup": 2, "brightness_up": 2, "xf86monbrightnessup": 2,
        "brightnessdown": 3, "brightness_down": 3, "xf86monbrightnessdown": 3,
        "playpause": 16, "play_pause": 16, "xf86audioplay": 16, "xf86audiopause": 16,
        "nexttrack": 17, "next_track": 17, "xf86audionext": 17,
        "previoustrack": 18, "previous_track": 18, "xf86audioprev": 18,
    ]

    private static let characterNames: [String: Character] = [
        "minus": "-", "plus": "+", "equal": "=", "comma": ",", "period": ".", "slash": "/", "backslash": "\\",
        "semicolon": ";", "colon": ":", "apostrophe": "'", "quotedbl": "\"", "grave": "`", "asciitilde": "~",
        "bracketleft": "[", "bracketright": "]", "braceleft": "{", "braceright": "}",
        "parenleft": "(", "parenright": ")", "underscore": "_", "question": "?", "exclam": "!", "at": "@",
        "numbersign": "#", "dollar": "$", "percent": "%", "asciicircum": "^", "ampersand": "&", "asterisk": "*",
        "less": "<", "greater": ">", "bar": "|",
    ]
}
