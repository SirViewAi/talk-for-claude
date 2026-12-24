import AppKit
import JarvisCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let preferences = Preferences()
    private(set) lazy var assistant = Assistant(preferences: preferences)
    private(set) lazy var captions = CaptionPanel(assistant: assistant) { [weak self] in self?.openSettings() }
    private(set) var settings: NSWindow?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "drop.halffull", accessibilityDescription: "Jarvis")
        item.menu = NSMenu()
        item.menu?.delegate = self
        statusItem = item

        assistant.onControl = { [weak self] in self?.makeWay($0) }
        showWatching()
        captions.orderFrontRegardless()
        assistant.start()
        if !assistant.hasKey || Permission.allCases.contains(where: { !$0.isGranted }) { openSettings() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { assistant.stop() }

    /// Our own windows aren't in the pictures the model gets, so none of them may be in the way of its mouse
    /// or take its keys.
    private func makeWay(_ isInControl: Bool) {
        if isInControl {
            captions.releaseKeyboard()
            if settings?.isVisible == true { NSApp.hide(nil) }
        } else if NSApp.isHidden {
            NSApp.unhideWithoutActivation()
        }
    }

    /// An eye in the menu bar for as long as it's watching the screen, wherever the strip is.
    private func showWatching() {
        let isWatching = withObservationTracking { assistant.isWatching } onChange: { [weak self] in
            Task { @MainActor in self?.showWatching() }
        }
        statusItem?.button?.image = NSImage(systemSymbolName: isWatching ? "eye.fill" : "drop.halffull", accessibilityDescription: isWatching ? "Jarvis, ekranını izliyor" : "Jarvis")
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, key: String = "", isOn: Bool = false) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.state = isOn ? .on : .off
        }
        if assistant.isBusy { add("Durdur", #selector(stopAssistant)) }
        add("Yazarak sor…", #selector(typeToAssistant))
        add("Mikrofon", #selector(toggleMicrophone), isOn: assistant.isMicrophoneOn)
        add("Ekranımı izle", #selector(toggleWatching), isOn: assistant.isWatching)
        add("Damlayı göster", #selector(toggleCaptions), isOn: captions.isVisible)
        menu.addItem(.separator())
        if !preferences.model.isFree {
            menu.addItem(withTitle: "Bugün \(assistant.spending.today.formatted(.currency(code: "USD").precision(.fractionLength(2)))) harcandı", action: nil, keyEquivalent: "").isEnabled = false
            menu.addItem(.separator())
        }
        add("Ayarlar…", #selector(openSettings), key: ",")
        menu.addItem(withTitle: "Jarvis'ten çık", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func stopAssistant() { assistant.stop() }
    @objc private func typeToAssistant() { captions.startTyping() }
    @objc private func toggleMicrophone() { assistant.setMicrophone(on: !assistant.isMicrophoneOn) }
    @objc private func toggleWatching() { assistant.watch(!assistant.isWatching) }
    @objc private func toggleCaptions() { if captions.isVisible { captions.orderOut(nil) } else { captions.orderFrontRegardless() } }

    @objc func openSettings() {
        let window = settings ?? {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(preferences: preferences, assistant: assistant)))
            window.title = "Jarvis Ayarları"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settings = window
            return window
        }()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Never visible for an app without a Dock icon, but copy and paste in text fields go through it.
    private func makeMainMenu() {
        let edit = NSMenu(title: "Düzen")
        edit.addItem(withTitle: "Geri Al", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Kes", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopyala", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Yapıştır", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Tümünü Seç", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Kapat", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let main = NSMenu()
        let item = NSMenuItem()
        item.submenu = edit
        main.addItem(item)
        NSApp.mainMenu = main
    }
}
