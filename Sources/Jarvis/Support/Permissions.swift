import AppKit
import AVFoundation

/// The three things macOS asks the user about before the assistant can hear, see and act.
enum Permission: CaseIterable, Identifiable {
    case microphone, screen, accessibility

    var id: Self { self }

    var name: String {
        switch self {
        case .microphone: "Mikrofon"
        case .screen: "Ekran kaydı"
        case .accessibility: "Erişilebilirlik"
        }
    }

    var purpose: String {
        switch self {
        case .microphone: "Seni duymak için"
        case .screen: "Ekranını görmek için"
        case .accessibility: "Fareyi, klavyeyi ve pencereleri kullanmak için"
        }
    }

    var isGranted: Bool {
        switch self {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .screen: CGPreflightScreenCaptureAccess()
        case .accessibility: AXIsProcessTrusted()
        }
    }

    /// Shows the system's question, or its settings page once the question has been answered with no.
    func request() async {
        switch self {
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .audio) } else { openSettings("Privacy_Microphone") }
        case .screen:
            if !CGRequestScreenCaptureAccess() { openSettings("Privacy_ScreenCapture") }
        case .accessibility:
            if !AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) { openSettings("Privacy_Accessibility") }
        }
    }

    private func openSettings(_ page: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)") { NSWorkspace.shared.open(url) }
    }
}
