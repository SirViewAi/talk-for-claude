import AppKit
import JarvisCore

/// Finds, opens and closes applications by the names people use for them.
enum Apps {
    struct Installed {
        let url: URL
        /// The file name and the translated names: "Calculator" and "Hesap Makinesi".
        let names: [String]
    }

    struct NotFound: LocalizedError {
        let name: String
        let similar: [String]
        var errorDescription: String? {
            "No app called \(name) was found." + (similar.isEmpty ? "" : " Similar ones: \(similar.joined(separator: ", ")).")
        }
    }

    private static var cache: (date: Date, apps: [Installed])?

    static var installed: [Installed] {
        if let cache, cache.date.timeIntervalSinceNow > -120 { return cache.apps }
        let folders = [
            "/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications", NSHomeDirectory() + "/Applications",
        ]
        var urls = [URL(filePath: "/System/Library/CoreServices/Finder.app")]
        for folder in folders {
            let entries = (try? FileManager.default.contentsOfDirectory(at: URL(filePath: folder), includingPropertiesForKeys: nil)) ?? []
            for entry in entries {
                if entry.pathExtension == "app" {
                    urls.append(entry)
                } else if entry.hasDirectoryPath {
                    // Suites such as Adobe's keep their apps one folder down.
                    urls += ((try? FileManager.default.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "app" }
                }
            }
        }
        let apps = urls.map { url in
            let shown = (try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName) ?? ""
            let names = [url.deletingPathExtension().lastPathComponent, shown.replacingOccurrences(of: ".app", with: "")] + turkishNames(of: url)
            return Installed(url: url, names: names.filter { !$0.isEmpty })
        }
        cache = (.now, apps)
        return apps
    }

    /// People say "Hesap Makinesi" even when their Mac is set to English.
    private static func turkishNames(of app: URL) -> [String] {
        let resources = app.appending(path: "Contents/Resources")
        func strings(_ path: String) -> [String: Any]? {
            guard let data = try? Data(contentsOf: resources.appending(path: path)) else { return nil }
            return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        }
        let table = strings("InfoPlist.loctable")?["tr"] as? [String: Any] ?? strings("tr.lproj/InfoPlist.strings") ?? [:]
        return ["CFBundleDisplayName", "CFBundleName"].compactMap { table[$0] as? String }
    }

    private static func key(_ name: String) -> String {
        name.lowercased(with: Locale(identifier: "tr_TR")).replacingOccurrences(of: "ı", with: "i")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    /// Matches up to this rank leave no real doubt about which app is meant.
    private static let surest = 1

    /// 0 is an exact match; nil is no match.
    private static func rank(_ name: String, for query: String) -> Int? {
        func words(_ text: String) -> [String] { text.split { !$0.isLetter && !$0.isNumber }.map { key(String($0)) } }
        let parts = words(name), asked = words(query)
        let name = key(name), query = key(query)
        guard !name.isEmpty, !query.isEmpty else { return nil }
        if name == query { return 0 }
        // Whole words: "Code" is Visual Studio Code, not Xcode, and "Word" is Microsoft Word, not WordPress.
        if parts.contains(asked) { return surest }
        if name.hasPrefix(query) { return 2 }
        // "Hesap makinası", or a letter the recogniser got wrong.
        if query.count >= 6 && editDistance(name, query) <= query.count / 6 { return 3 }
        if query.count >= 3 && name.contains(query) { return 4 }
        if name.count >= 4 && query.contains(name) { return 5 }
        return nil
    }

    static func find(_ name: String) throws -> URL {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
        let ranked = installed.compactMap { app -> (Installed, Int, Int)? in
            guard let best = app.names.compactMap({ n in rank(n, for: name).map { ($0, n.count) } }).min(by: { $0 < $1 }) else { return nil }
            return (app, best.0, best.1)
        }
        let best = ranked.min { ($0.1, $0.2) < ($1.1, $1.2) }
        // Prefer what is already open, which may be running from a place we don't look in. But only when no
        // other name fits better: with Mailchimp open, "Mail" is still Mail.
        if let open = matches(name).first, let url = open.app.bundleURL, open.rank <= best?.1 ?? .max { return url }
        if let best { return best.0.url }
        let start = key(name).prefix(2)
        throw NotFound(name: name, similar: Array(Set(installed.compactMap(\.names.last).filter { key($0).hasPrefix(start) })).sorted().prefix(6).map(\.self))
    }

    /// Regular apps that are running, without us.
    static var running: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
    }

    /// `sure` accepts only a name that can't mean another app, running or not: with Notes closed, "Notlar" isn't
    /// Voice Memos, although that is called "Sesli Notlar".
    static func running(_ name: String, sure: Bool = false) -> NSRunningApplication? {
        let matches = matches(name)
        guard sure else { return matches.first?.app }
        guard let best = matches.first, best.rank <= surest else { return nil }
        if best.rank == 0 { return best.app }
        let isMeantForAnother = installed.contains { $0.names.contains { rank($0, for: name) == 0 } }
        return isMeantForAnother || matches.dropFirst().first?.rank == best.rank ? nil : best.app
    }

    /// The running apps the name fits, best first.
    private static func matches(_ name: String) -> [(app: NSRunningApplication, rank: Int)] {
        let installed = installed
        return running.compactMap { app -> (app: NSRunningApplication, rank: Int)? in
            let translated = installed.first { $0.url.lastPathComponent == app.bundleURL?.lastPathComponent }?.names ?? []
            let names = [app.localizedName, app.bundleURL?.deletingPathExtension().lastPathComponent].compactMap(\.self) + translated
            if app.bundleIdentifier?.lowercased() == name.lowercased() { return (app, 0) }
            return names.compactMap { rank($0, for: name) }.min().map { (app, $0) }
        }
        .sorted { $0.rank < $1.rank }
    }

    /// Waits for a launch, which can take many seconds. macOS can't take it back, but once the user has said
    /// "dur", nothing has to wait for it any more.
    static func launch(_ begin: (@escaping @Sendable (NSRunningApplication?, (any Error)?) -> Void) -> Void) async throws -> NSRunningApplication {
        let (results, continuation) = AsyncThrowingStream<NSRunningApplication, any Error>.makeStream()
        begin { app, error in
            if let app { continuation.yield(app) }
            continuation.finish(throwing: error)
        }
        for try await app in results { return app }
        throw CancellationError()
    }

    /// Opens an app, or brings it forward, and waits until it really is in front with a window.
    static func open(_ name: String) async throws -> (app: NSRunningApplication, window: Window?, isInFront: Bool) {
        let url = try find(name)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app = try await launch { NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: $0) }
        var window: Window?
        for attempt in 0..<34 {
            window = Windows.all.first { $0.processID == app.processIdentifier }
            let isInFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
            if window != nil && isInFront { return (app, window, true) }
            // Some apps open behind the current one.
            if attempt == 8 || attempt == 18 { app.activate() }
            try await Task.sleep(for: .milliseconds(150))
        }
        return (app, window, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier)
    }

    enum QuitResult { case closed, stillOpen, notRunning }

    /// Asks an app to quit the way the menu does, so it can offer to save. Never forces it.
    static func quit(_ name: String) async throws -> (String, QuitResult) {
        guard let app = running(name, sure: true) else {
            // Closing the wrong app can lose work, so a rough match is only offered, not taken.
            if let similar = running(name)?.localizedName { throw InputError(errorDescription: "No running app is called \(name). Did they mean \(similar)?") }
            return (name, .notRunning)
        }
        let shown = app.localizedName ?? name
        app.terminate()
        for _ in 0..<20 {
            if app.isTerminated { return (shown, .closed) }
            try await Task.sleep(for: .milliseconds(150))
        }
        return (shown, app.isTerminated ? .closed : .stillOpen)
    }
}
