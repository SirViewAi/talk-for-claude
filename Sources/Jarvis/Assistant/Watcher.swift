import CoreGraphics
import Foundation
import JarvisCore

/// Keeps an eye on the screen between requests and speaks up when something matters.
///
/// Whether anything changed is decided here, by comparing tiny pictures of all monitors. Only a changed one
/// that has come to rest is shown to the model, and not more often than the user allows.
final class Watcher {
    var isBusy: () -> Bool = { false }
    var interval: () -> Double = { 20 }
    /// Asks the model about one picture.
    var look: (Display, _ focus: String?) async -> Void = { _, _ in }

    private(set) var focus: String?
    private var task: Task<Void, Never>?

    var isOn: Bool { task != nil }

    func start(focus: String?) {
        stop()
        self.focus = focus
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
        focus = nil
    }

    private func run() async {
        // An alert changes 2 to 3 % of a monitor, an error in a terminal 1 %, a progress bar that is done 0.4 %.
        // The clock in the menu bar changes less than 0.1 %.
        let noticeable = focus == nil ? 0.005 : 0.002
        // What is there now isn't news.
        var seen: [CGDirectDisplayID: [UInt8]] = [:]
        var previous: [CGDirectDisplayID: [UInt8]] = [:]
        var lastLook = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !isBusy() else { continue }
            var news: (display: Display, picture: [UInt8], change: Double, isAtRest: Bool)?
            for display in Displays.all {
                guard let picture = try? await ScreenCapture.thumbnail(of: display) else { continue }
                let before = previous.updateValue(picture, forKey: display.id) ?? picture
                guard let last = seen[display.id] else {
                    seen[display.id] = picture
                    continue
                }
                let change = ScreenCapture.difference(last, picture)
                guard change > noticeable, change > news?.change ?? 0 else { continue }
                news = (display, picture, change, ScreenCapture.difference(before, picture) < 0.01)
            }
            let waited = lastLook.duration(to: .now)
            // A playing video never comes to rest; look at it now and then all the same.
            guard let news, waited >= .seconds(interval()), news.isAtRest || waited >= .seconds(interval() * 3), !Task.isCancelled else { continue }
            seen[news.display.id] = news.picture
            lastLook = .now
            await look(news.display, focus)
        }
    }
}
