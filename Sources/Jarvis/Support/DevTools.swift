#if DEBUG
import AppKit
import JarvisCore

/// Command line helpers for working on the app. They aren't part of the released build, which any program can
/// start and which may use the mouse and see the screen.
enum DevTools {
    /// Runs what the arguments ask for. Returns false when the app itself should start.
    static func run(_ delegate: AppDelegate) -> Bool {
        if CommandLine.arguments.contains("--check") {
            Task { await SelfCheck.run(saveTo: argument(after: "--check")) }
            return true
        }
        if let x = argument(after: "--check-panel").flatMap(Double.init), let y = CommandLine.arguments.last.flatMap(Double.init) {
            SelfCheck.showPanel(x: x, y: y)
        }
        if CommandLine.arguments.contains("--check-voice") {
            Task {
                let failures = await VoiceCheck.runSpeaker() + VoiceCheck.run()
                exit(failures == 0 ? 0 : 1)
            }
            return true
        }
        if let folder = argument(after: "--film") {
            Task { await film(delegate, into: folder, seconds: argument(after: folder).flatMap(Double.init) ?? 10) }
            return false
        }
        if let path = argument(after: "--draw-icon") {
            drawIcon(to: path)
            exit(0)
        }
        if let name = argument(after: "--find-app") {
            do { print(name, "→", try Apps.find(name).path) } catch { print(error.localizedDescription) }
            exit(0)
        }
        guard let request = argument(after: "--ask") else { return false }
        // One request without the microphone.
        let assistant = Assistant(preferences: Preferences())
        Task {
            assistant.applyVoice()
            assistant.ask(request)
            await assistant.finish()
            finish(assistant)
        }
        return true
    }

    private static func finish(_ assistant: Assistant) -> Never {
        for entry in assistant.journal.entries { print("\(entry.speaker.rawValue): \(entry.text)") }
        if let problem = assistant.problem { print("sorun: \(problem.text)") }
        exit(assistant.problem == nil ? 0 : 1)
    }

    /// `--film folder seconds`: runs the real app and photographs the caption strip twice a second.
    /// `--settings` photographs the settings first, `--hover` puts the pointer on the strip.
    static func film(_ delegate: AppDelegate, into folder: String, seconds: Double) async {
        try? await Task.sleep(for: .milliseconds(700))
        if CommandLine.arguments.contains("--settings") {
            delegate.openSettings()
            try? await Task.sleep(for: .seconds(1.6))
            if let window = delegate.settings {
                if let image = try? await SelfCheck.photo(of: window) { SelfCheck.save(image, "ayarlar-ust.png", folder) }
                func scrollView(in view: NSView?) -> NSScrollView? { view as? NSScrollView ?? view?.subviews.lazy.compactMap(scrollView).first }
                if let scroll = scrollView(in: window.contentView), let document = scroll.documentView {
                    for (name, share) in [("orta", 0.5), ("alt", 1.0)] {
                        document.scroll(NSPoint(x: 0, y: (document.frame.height - scroll.contentView.bounds.height) * (document.isFlipped ? share : 1 - share)))
                        try? await Task.sleep(for: .milliseconds(400))
                        if let image = try? await SelfCheck.photo(of: window) { SelfCheck.save(image, "ayarlar-\(name).png", folder) }
                    }
                }
                window.close()
            }
        }
        if CommandLine.arguments.contains("--hover") {
            let home = Mouse.location
            let panel = delegate.captions.frame
            try? await Mouse().move(to: CGPoint(x: panel.midX, y: (NSScreen.screens.first?.frame.height ?? 0) - panel.minY - 45))
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                try? await Mouse().move(to: home)
            }
        }
        let start = ContinuousClock.now
        var number = 0
        while start.duration(to: .now) < .seconds(seconds) {
            if let image = try? await SelfCheck.photo(of: delegate.captions) { SelfCheck.save(image, String(format: "kare-%02d-%@.png", number, "\(delegate.assistant.phase)"), folder) }
            number += 1
            try? await Task.sleep(for: .milliseconds(420))
        }
        finish(delegate.assistant)
    }

    /// The app's icon: the speaking flower on a sheet of paper.
    static func drawIcon(to path: String) {
        let size = 1024
        guard let flower = DropRenderer()?.picture(of: .speaking, level: 0.3, seconds: 0.36, size: 1400),
            let context = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return print("Metal yok") }
        let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
        context.addPath(CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil))
        context.setFillColor(CGColor(srgbRed: 0.90, green: 0.93, blue: 0.95, alpha: 1))
        context.fillPath()
        context.interpolationQuality = .high
        context.draw(flower, in: tile.insetBy(dx: 62, dy: 62))
        if let image = context.makeImage() { try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(filePath: path)) }
    }
}
#endif
