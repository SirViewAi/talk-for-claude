import Foundation
import JarvisCore
import Observation

/// What the user listens through. Over speakers the microphone hears the assistant too.
enum Listening: String, CaseIterable, Identifiable {
    case automatic, headphones, speakers
    var id: String { rawValue }
}

/// The user's choices. Everything here can also be given on the command line, e.g. `-listenMode always`.
@Observable final class Preferences {
    private let store = UserDefaults.standard

    var modelID: String { didSet { store.set(modelID, forKey: "modelID") } }
    var effort: Effort { didSet { store.set(effort.rawValue, forKey: "effort") } }
    var listenMode: Attention.Mode { didSet { store.set(listenMode.rawValue, forKey: "listenMode") } }
    /// How long a pause ends a sentence, in seconds.
    var endSilence: Double { didSet { store.set(endSilence, forKey: "endSilence") } }
    var language: String { didSet { store.set(language, forKey: "language") } }
    var microphoneUID: String? { didSet { store.set(microphoneUID, forKey: "microphoneUID") } }
    var voiceID: String? { didSet { store.set(voiceID, forKey: "voiceID") } }
    var listensThrough: Listening { didSet { store.set(listensThrough.rawValue, forKey: "listensThrough") } }
    var speechRate: Double { didSet { store.set(speechRate, forKey: "speechRate") } }
    /// Whether the assistant gets to look at the screen at all.
    var seesScreen: Bool { didSet { store.set(seesScreen, forKey: "seesScreen") } }
    /// The shortest time between two unprompted looks while watching, in seconds.
    var watchInterval: Double { didSet { store.set(watchInterval, forKey: "watchInterval") } }
    /// Which model looks at the screen while watching. That happens up to hundreds of times an hour.
    var watchModelID: String { didSet { store.set(watchModelID, forKey: "watchModelID") } }
    var hasDailyLimit: Bool { didSet { store.set(hasDailyLimit, forKey: "hasDailyLimit") } }
    /// In US dollars.
    var dailyLimit: Double { didSet { store.set(dailyLimit, forKey: "dailyLimit") } }

    // Only for tests: play through another device than the system's, and amplify a quiet virtual one.
    let outputUID: String?
    let microphoneGain: Float

    var model: Model { .named(modelID) }
    var watchModel: Model { .named(watchModelID) }
    var spendingLimit: Double? { hasDailyLimit ? dailyLimit : nil }

    init() {
        store.register(defaults: [
            "modelID": Model.opus.id, "effort": Effort.low.rawValue, "listenMode": Attention.Mode.wakeWord.rawValue,
            "endSilence": 0.75, "language": "tr-TR", "speechRate": 0.52, "seesScreen": true, "watchInterval": 20.0,
            "watchModelID": Model.haiku.id, "hasDailyLimit": true, "dailyLimit": 5.0,
        ])
        modelID = store.string(forKey: "modelID") ?? Model.opus.id
        effort = store.string(forKey: "effort").flatMap(Effort.init) ?? .low
        listenMode = store.string(forKey: "listenMode").flatMap(Attention.Mode.init) ?? .wakeWord
        endSilence = store.double(forKey: "endSilence")
        language = store.string(forKey: "language") ?? "tr-TR"
        microphoneUID = store.string(forKey: "microphoneUID")
        voiceID = store.string(forKey: "voiceID")
        listensThrough = store.string(forKey: "listensThrough").flatMap(Listening.init) ?? .automatic
        speechRate = store.double(forKey: "speechRate")
        seesScreen = store.bool(forKey: "seesScreen")
        watchInterval = store.double(forKey: "watchInterval")
        watchModelID = store.string(forKey: "watchModelID") ?? Model.haiku.id
        hasDailyLimit = store.bool(forKey: "hasDailyLimit")
        dailyLimit = store.double(forKey: "dailyLimit")
        outputUID = store.string(forKey: "outputUID")
        microphoneGain = store.object(forKey: "microphoneGain") == nil ? 1 : store.float(forKey: "microphoneGain")
    }
}

/// What the API has cost today, as an estimate from token counts and list prices.
@Observable final class Spending {
    private let store = UserDefaults.standard
    private var day: String
    private(set) var today: Double

    init() {
        day = Self.dayName()
        today = UserDefaults.standard.string(forKey: "spendingDay") == Self.dayName() ? UserDefaults.standard.double(forKey: "spendingAmount") : 0
    }

    func add(_ usage: Usage, on model: Model) {
        if day != Self.dayName() {
            day = Self.dayName()
            today = 0
        }
        today += usage.cost(on: model)
        store.set(day, forKey: "spendingDay")
        store.set(today, forKey: "spendingAmount")
    }

    /// A limit of zero spends nothing; only the switch lifts it.
    func isOver(_ limit: Double?) -> Bool { limit.map { (day == Self.dayName() ? today : 0) >= $0 } ?? false }

    /// The user's day, not Greenwich's.
    private static func dayName() -> String { Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()) }
}
