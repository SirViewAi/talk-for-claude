import Foundation
import Speech

/// Languages the assistant can both hear and speak on this Mac.
enum Languages {
    static func supported() async -> [String] {
        await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
            .filter { !Speaker.voices(for: $0).isEmpty }
            .sorted { name($0).localizedCompare(name($1)) == .orderedAscending }
    }

    static func name(_ identifier: String) -> String {
        Locale(identifier: "tr_TR").localizedString(forIdentifier: identifier)?.capitalized(with: Locale(identifier: "tr_TR")) ?? identifier
    }
}
