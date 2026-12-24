#if DEBUG
import AppKit
import Carbon.HIToolbox
import JarvisCore
import ScreenCaptureKit

/// `Jarvis --check [folder]` tries the parts that touch the real Mac and reports what worked.
/// It types and clicks only in a window of its own.
enum SelfCheck {
    private static var failures = 0

    private static func report(_ ok: Bool, _ text: String) {
        if !ok { failures += 1 }
        print(ok ? "  ✓" : "  ✗", text)
    }

    static func run(saveTo folder: String?) async {
        let home = Mouse.location
        await captures(folder)
        await pointer()
        await window()
        takeover()
        await marks(folder)
        try? await Mouse().move(to: home)
        print(failures == 0 ? "Hepsi çalışıyor." : "\(failures) sorun var.")
        exit(failures == 0 ? 0 : 1)
    }

    static func save(_ image: CGImage, _ name: String, _ folder: String?) {
        guard let folder else { return }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: name))
    }

    private static func captures(_ folder: String?) async {
        print("Ekran")
        for display in Displays.all {
            do {
                let start = ContinuousClock.now
                let image = try await ScreenCapture.shot(of: display)
                let taken = start.duration(to: .now)
                let block = await ScreenCapture.block(for: image)
                let size = (block["source"]?["data"]?.string?.utf8.count ?? 0) / 1024
                report(image.width == display.map.shot.width && image.height == display.map.shot.height,
                    "\(display.number). \(display.name): \(image.width)×\(image.height), \(taken.formatted(.units(allowed: [.milliseconds]))), \(size) KB")
                save(image, "ekran-\(display.number).png", folder)
                let corner = CGRect(x: 0, y: 0, width: 300, height: 180)
                let zoom = try await ScreenCapture.zoom(into: corner, of: display)
                report(zoom.width > Int(corner.width), "   yakınlaştırma 300×180 nokta → \(zoom.width)×\(zoom.height)")
                save(zoom, "yakin-\(display.number).png", folder)
                let thumbStart = ContinuousClock.now
                let a = try await ScreenCapture.thumbnail(of: display)
                print("    küçük resim:", thumbStart.duration(to: .now).formatted(.units(allowed: [.milliseconds])), a.count, "piksel")
            } catch { report(false, "\(display.number). \(display.name): \(error.localizedDescription)") }
        }
    }

    private static func pointer() async {
        print("İmleç")
        let mouse = Mouse()
        for display in Displays.all {
            let (w, h) = (display.map.shot.width, display.map.shot.height)
            var worst = 0.0, exact = 0, tried = 0
            for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1), (w / 2, h / 2), (w / 3, h / 4), (w / 2 + 1, h / 2)] {
                guard let target = display.map.global(x: Double(x), y: Double(y)) else { report(false, "\(x),\(y) dışarıda"); continue }
                tried += 1
                do { try await mouse.move(to: target) } catch { report(false, "(\(x), \(y)): \(error.localizedDescription)"); continue }
                let now = Mouse.location
                worst = max(worst, abs(now.x - target.x), abs(now.y - target.y))
                if let pixel = display.map.pixel(at: now), pixel == (x, y) { exact += 1 }
            }
            report(exact == tried, "\(display.number). ekranda \(exact)/\(tried) nokta tam pikselinde, en büyük sapma \(String(format: "%.2f", worst)) nokta")
        }
    }

    private final class Trigger: NSObject {
        var count = 0
        @objc func pull() { count += 1 }
    }

    private static func window() async {
        print("Klavye ve tıklama (kendi penceresinde)")
        let trigger = Trigger()
        let menu = NSMenu()
        menu.addItem(withTitle: "Ayarlar", action: #selector(Trigger.pull), keyEquivalent: ",").target = trigger
        let main = NSMenu()
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = menu
        NSApp.mainMenu = main
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Jarvis denetimi"
        window.isReleasedWhenClosed = false
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return report(false, "Yazı alanı açılamadı; yazma denenmedi") }
        text.font = .systemFont(ofSize: 15)
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        window.contentView = scroll
        window.center()
        window.level = .floating
        let hands = Hands(marks: MarkBoard())
        hands.noteScreen()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(text)
        defer { window.close() }
        func ready() -> Bool { NSApp.isActive && window.isKeyWindow }
        func comeForward() async {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(500))
            guard !ready() else { return }
            // macOS lets no app push itself forward while another is in use, but it does follow a click.
            try? await Mouse().click(at: CGPoint(x: window.frame.midX, y: (NSScreen.screens.first?.frame.height ?? 0) - window.frame.maxY + 14))
            try? await Task.sleep(for: .milliseconds(400))
        }
        await comeForward()
        /// Runs before every key. Without it the sample text would go wherever the user has just clicked.
        func onlyHere() throws { if !ready() { throw InputError(errorDescription: "Odak başka pencereye geçti, yazma kesildi") } }
        guard ready() else { return report(false, "Pencere öne gelmedi; yazma denenmedi") }

        let keyboard = Keyboard(), mouse = Mouse()
        /// Runs calls the way the model's are run, and says whether all of them were carried out. `Hands` types
        /// into whatever is in front, as it should, so this makes sure that it's our window.
        func carriesOut(_ calls: [(name: String, input: JSON)], typing: Bool = true) async throws -> Bool {
            if typing { try onlyHere() }
            let results = await hands.run(calls.enumerated().map { ToolCall(id: "\($0)", toolset: "computer", name: $1.name, input: $1.input) }, takeControl: {}) { _ in }
            return !results.contains { $0["is_error"]?.bool == true }
        }
        do {
            // This window has just come to the front, and the model hasn't been told.
            hands.maySee = { false }
            hands.sparesOwnWindows = false
            let typedBlindly = try await carriesOut([("type", ["text": "x"])])
            let typedAfterMoving = try await carriesOut([("wait", ["duration": 0]), ("scroll", ["scroll_direction": "down", "scroll_amount": 0]), ("key", ["text": "x"])])
            report(!typedBlindly && !typedAfterMoving && text.string.isEmpty, "modelin haberi olmadan öne gelen pencereye yazılmıyor")
            hands.sparesOwnWindows = true
            hands.noteScreen()
            let typedIntoItself = try await carriesOut([("type", ["text": "x"])])
            report(!typedIntoItself && text.string.isEmpty, "Jarvis kendi penceresine yazmıyor")
            hands.sparesOwnWindows = false
            hands.noteScreen()
            let typedKnowingly = try await carriesOut([("type", ["text": "ab"]), ("key", ["text": "c"]), ("hold_key", ["text": "Left", "duration": 0.05])])
            try await Task.sleep(for: .milliseconds(100))
            report(typedKnowingly && text.string == "abc", "bildiği pencereye yazılıyor")
            text.string = ""

            guard ready() else { return report(false, "Odak başka pencereye geçti") }
            let sample = "Şu çığ öyküsü: ĞÜŞİÖÇ ğüşıöç, €5 @ev #1 {a}[b]\\ \"tırnak\" 'x' 😀\nikinci satır\tsekme"
            let start = ContinuousClock.now
            try await keyboard.type(sample) { _ in try onlyHere() }
            try await Task.sleep(for: .milliseconds(150))
            report(text.string == sample, "Türkçe metin birebir yazıldı (\(sample.count) karakter, \(start.duration(to: .now).formatted(.units(allowed: [.milliseconds]))))")
            if text.string != sample { print("      yazılan:", text.string.debugDescription) }

            guard ready() else { return report(false, "Odak başka pencereye geçti") }
            // Menus normally provide these; this bare window has none, so route them by hand.
            let shortcuts = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.modifierFlags.contains(.command) else { return event }
                switch event.charactersIgnoringModifiers { case "a": text.selectAll(nil); return nil; case "x": text.cut(nil); return nil; default: return event }
            }
            defer { if let shortcuts { NSEvent.removeMonitor(shortcuts) } }
            try await keyboard.press(KeyCombo("cmd+a")) { try onlyHere() }
            try await Task.sleep(for: .milliseconds(80))
            report(text.selectedRange().length == (text.string as NSString).length, "cmd+a hepsini seçti")
            try await keyboard.press(KeyCombo("BackSpace")) { try onlyHere() }
            try await keyboard.type("bir iki uc") { _ in try onlyHere() }
            try await keyboard.press(KeyCombo("shift+Left"), times: 2) { try onlyHere() }
            try await Task.sleep(for: .milliseconds(80))
            report(text.selectedRange() == NSRange(location: 8, length: 2), "shift+ok tuşu iki harf seçti")
            try await keyboard.press(KeyCombo("Right")) { try onlyHere() }
            // Not a letter: macOS answers a held letter with its accent menu instead of repeating it.
            try await keyboard.hold(KeyCombo("Left"), seconds: 0.55) { try onlyHere() }
            try await Task.sleep(for: .milliseconds(80))
            let repeats = 10 - text.selectedRange().location
            report((3...8).contains(repeats), "basılı tutulan ok tuşu tekrarladı (\(repeats) kez)")

            try await keyboard.press(KeyCombo("cmd+,")) { try onlyHere() }
            try await Task.sleep(for: .milliseconds(120))
            report(trigger.count == 1, "⌘, bu klavyede de ayarlar kısayolunu buluyor")

            func point(of range: NSRange) -> CGPoint {
                let rect = text.firstRect(forCharacterRange: range, actualRange: nil)
                return CGPoint(x: rect.midX, y: (NSScreen.screens.first?.frame.height ?? 0) - rect.midY)
            }
            try await mouse.click(count: 2, at: point(of: NSRange(location: 4, length: 3)))
            try await Task.sleep(for: .milliseconds(100))
            report(text.selectedRange() == NSRange(location: 4, length: 3), "çift tıklama kelimeyi seçti")
            let first = point(of: NSRange(location: 0, length: 1)), last = point(of: NSRange(location: 6, length: 1))
            try await mouse.drag(from: CGPoint(x: first.x - 3, y: first.y), to: CGPoint(x: last.x + 3, y: last.y))
            try await Task.sleep(for: .milliseconds(100))
            report(text.selectedRange() == NSRange(location: 0, length: 7), "sürükleme \"bir iki\" metnini seçti (\(text.selectedRange()))")

            text.string = (1...300).map { "satır \($0)" }.joined(separator: "\n")
            text.scrollToBeginningOfDocument(nil)
            try await Task.sleep(for: .milliseconds(100))
            let top = scroll.contentView.bounds.minY
            try await mouse.scroll(down: 3, right: 0)
            try await Task.sleep(for: .milliseconds(200))
            let moved = scroll.contentView.bounds.minY - top
            report(moved > 150, "3 tık aşağı kaydırma belgeyi \(Int(moved)) nokta ilerletti")

            // Another program's window comes up right where the model is about to click.
            let spot = CGPoint(x: window.frame.midX, y: (NSScreen.screens.first?.frame.height ?? 0) - window.frame.midY)
            try await mouse.move(to: spot)
            hands.noteScreen()
            let before = Surface.now
            let stranger = Process()
            stranger.executableURL = Bundle.main.executableURL
            stranger.arguments = ["--check-panel", "\(window.frame.midX)", "\(window.frame.midY)"]
            try stranger.run()
            defer { stranger.terminate() }
            for _ in 0..<40 where before.change(at: spot, in: .now) == nil { try await Task.sleep(for: .milliseconds(100)) }
            let pressedBlindly = try await carriesOut([("left_click", [:])], typing: false)
            report(before.change(at: spot, in: .now) != nil && !pressedBlindly, "modelin haberi olmadan açılan pencereye tıklanmıyor")
            hands.noteScreen()
            let pressedKnowingly = try await carriesOut([("left_click", [:])], typing: false)
            report(pressedKnowingly, "gördüğü pencereye tıklanıyor")
            stranger.terminate()
            stranger.waitUntilExit()
            await comeForward()

            let wasPassword = Interface.isPasswordFocused
            let secret = NSSecureTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
            window.contentView?.addSubview(secret)
            window.makeFirstResponder(secret)
            try await Task.sleep(for: .milliseconds(150))
            report(!wasPassword && Interface.isPasswordFocused, "şifre alanı normal alandan ayırt edildi")
            hands.noteScreen()
            var typedSecret = false
            for call: (String, JSON) in [("type", ["text": "x"]), ("key", ["text": "x"]), ("key", ["text": "space"]), ("key", ["text": "cmd+v"]), ("hold_key", ["text": "x", "duration": 0.05])] {
                if try await carriesOut([call]) { typedSecret = true }
            }
            try await Task.sleep(for: .milliseconds(100))
            report(!typedSecret && secret.stringValue.isEmpty, "şifre alanına hiçbir yolla yazılmıyor")
            let escape = HotKey.escape()
            var escapes = 0
            escape.onChange = { if $0 { escapes += 1 } }
            escape.isOn = true
            try await keyboard.press(KeyCombo("Escape")) { try onlyHere() }
            try await Task.sleep(for: .milliseconds(150))
            escape.isOn = false
            report(escapes == 1 && IsSecureEventInputEnabled(), "Esc, şifre alanı odaktayken de duyuluyor")
            window.makeFirstResponder(nil)
        } catch { report(false, error.localizedDescription) }
    }

    /// Plays the other program: a small window at a place, without taking the focus.
    static func showPanel(x: Double, y: Double) {
        let panel = NSPanel(contentRect: NSRect(x: x - 60, y: y - 30, width: 120, height: 60), styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Başka uygulama"
        panel.level = .statusBar
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
        withExtendedLifetime(panel) { NSApp.run() }
    }

    /// Feeds events straight to the guard. Nothing is really pressed.
    private static func takeover() {
        print("Kontrolü geri alma")
        let guardian = UserInput()
        var seen: [UserInput.Interruption] = []
        guardian.onInterruption = { seen.append($0) }
        func key(_ code: UInt16, ours: Bool) {
            guard let event = CGEvent(keyboardEventSource: ours ? CGEventSource.marked() : nil, virtualKey: code, keyDown: true) else { return }
            guardian.handle(.keyDown, event)
        }
        func scroll(_ distance: Int64, rolling: Bool = false) {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0) else { return }
            event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: distance)
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: rolling ? 2 : 0)
            guardian.handle(.scrollWheel, event)
        }
        func move(_ distance: Int64, ours: Bool = false) {
            guard let event = CGEvent(mouseEventSource: ours ? CGEventSource.marked() : nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left) else { return }
            event.setIntegerValueField(.mouseEventDeltaX, value: distance)
            guardian.handle(.mouseMoved, event)
        }
        key(53, ours: true)
        key(0, ours: false)
        move(500)
        report(seen.isEmpty, "Jarvis'in kendi Esc'i ve o çalışmıyorken yaptıkların durdurmaya yol açmıyor")
        key(53, ours: false)
        report(seen == [.escape], "senin Esc'in durduruyor")
        guardian.isGuarding = true
        seen = []
        move(500, ours: true)
        move(20)
        report(seen.isEmpty, "Jarvis'in kendi fare hareketi ve ufak bir sarsıntı durdurmuyor")
        move(60)
        move(60)
        report(seen == [.tookOver], "fareyi tutman kontrolü sana veriyor")
        key(0, ours: false)
        report(seen == [.tookOver, .tookOver], "klavyeye dokunman kontrolü sana veriyor")
        seen = []
        scroll(400, rolling: true)
        report(seen.isEmpty, "parmağını çektikten sonra kaymaya devam eden sayfa durdurmuyor")
        scroll(-60)
        scroll(-60)
        report(seen == [.tookOver], "sayfayı kaydırman kontrolü sana veriyor")
    }

    private static func marks(_ folder: String?) async {
        print("İşaretler")
        let board = MarkBoard()
        for display in Displays.all {
            let (w, h) = (display.bounds.width, display.bounds.height)
            board.show([
                Mark(display: display.id, shape: .circle, rect: CGRect(x: w * 0.12, y: h * 0.25, width: 160, height: 44), label: "Önce buraya bas"),
                Mark(display: display.id, shape: .box, rect: CGRect(x: w * 0.55, y: 4, width: 200, height: 30), label: "Menü burada"),
                Mark(display: display.id, shape: .arrow, rect: CGRect(x: w * 0.8, y: h * 0.75, width: 60, height: 30), label: "Bu kısmı izle"),
            ], replacing: true)
            board.controlled = display.id
            try? await Task.sleep(for: .milliseconds(900))
            do {
                let ours = try await withOverlay(display)
                save(ours, "isaret-\(display.number).png", folder)
                let clean = try await ScreenCapture.shot(of: display)
                func red(_ image: CGImage) -> Int { countMadder(image) }
                report(red(ours) > 1500, "\(display.number). ekranda işaretler çizildi (\(red(ours)) kırmızı piksel)")
                report(red(clean) < red(ours) / 5, "   modelin gördüğü görüntüde işaretler yok (\(red(clean)))")
            } catch { report(false, error.localizedDescription) }
        }
        board.show([Mark(display: Displays.all[0].id, shape: .spotlight, rect: CGRect(x: 700, y: 400, width: 420, height: 200), label: "Buraya odaklan")], replacing: true)
        board.controlled = nil
        try? await Task.sleep(for: .milliseconds(700))
        if let image = try? await withOverlay(Displays.all[0]) { save(image, "isik.png", folder) }
        board.clear()
        try? await Task.sleep(for: .milliseconds(500))
    }

    /// One of our windows by itself. Whatever else is on the user's screen is none of a test's business.
    static func photo(of window: NSWindow) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.windows.first(where: { Int($0.windowID) == window.windowNumber }) else { throw CaptureError(errorDescription: "yok") }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
        configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
        configuration.colorSpaceName = CGColorSpace.sRGB
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    private static func withOverlay(_ display: Display) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let target = content.displays.first(where: { $0.displayID == display.id }) else { throw CaptureError(errorDescription: "yok") }
        let configuration = SCStreamConfiguration()
        configuration.width = display.map.shot.width
        configuration.height = display.map.shot.height
        configuration.colorSpaceName = CGColorSpace.sRGB
        return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: target, excludingWindows: []), configuration: configuration)
    }

    private static func countMadder(_ image: CGImage) -> Int {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return stride(from: 0, to: pixels.count, by: 4).count {
            abs(Int(pixels[$0]) - 204) < 14 && abs(Int(pixels[$0 + 1]) - 26) < 22 && abs(Int(pixels[$0 + 2]) - 51) < 22
        }
    }
}
#endif
