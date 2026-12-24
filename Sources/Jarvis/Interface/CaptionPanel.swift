import AppKit
import JarvisCore
import SwiftUI

/// The floating strip at the bottom of the screen: the drop, and subtitles for the conversation.
///
/// The window itself is larger than what it shows and never changes size, so the strip can grow and
/// shrink smoothly. Its empty parts let clicks through.
final class CaptionPanel: NSPanel {
    private static let area = NSSize(width: 760, height: 470)
    private let assistant: Assistant

    init(assistant: Assistant, openSettings: @escaping () -> Void) {
        self.assistant = assistant
        super.init(contentRect: NSRect(origin: .zero, size: Self.area), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        canHide = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = NSHostingView(rootView: CaptionView(assistant: assistant, openSettings: openSettings).frame(width: Self.area.width, height: Self.area.height, alignment: .bottom))
        assistant.hands.beforeClick = { [weak self] in await self?.stepAside(for: $0) }
        assistant.hands.afterAction = { [weak self] in self?.comeBack() }
        restorePosition()
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: .main) { [weak self] _ in
            // Only where the user has dragged it, not where it had to go because a monitor was unplugged.
            MainActor.assumeIsolated { if NSEvent.pressedMouseButtons & 1 != 0 { self?.savePosition() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restorePosition() }
        }
    }

    // Typing into the strip must not need the app to become active.
    override var canBecomeKey: Bool { true }

    /// The bottom centre of the strip, which stays put while it grows upwards and sideways.
    private var anchor: NSPoint { NSPoint(x: frame.midX, y: frame.minY) }

    private func savePosition() {
        UserDefaults.standard.set([anchor.x, anchor.y], forKey: "captionPosition")
    }

    private func restorePosition() {
        if let saved = UserDefaults.standard.array(forKey: "captionPosition") as? [Double], saved.count == 2 {
            let point = NSPoint(x: saved[0], y: saved[1] + 40)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(point) }) {
                return setFrameOrigin(NSPoint(x: saved[0] - Self.area.width / 2, y: saved[1]))
            }
        }
        guard let visible = NSScreen.screens.first?.visibleFrame else { return }
        setFrameOrigin(NSPoint(x: visible.midX - Self.area.width / 2, y: visible.minY + 14))
    }

    /// Vanishes for a moment when the assistant has to click or scroll something behind the strip.
    private func stepAside(for point: CGPoint) async {
        guard let height = NSScreen.screens.first?.frame.height else { return }
        let shown = NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: UserDefaults.standard.bool(forKey: "showsHistory") ? frame.height : 150)
        guard isVisible, shown.contains(NSPoint(x: point.x, y: height - point.y)) else { return }
        comingBack?.cancel()
        alphaValue = 0
        ignoresMouseEvents = true
        try? await Task.sleep(for: .milliseconds(60))
    }

    private func comeBack() {
        guard ignoresMouseEvents else { return }
        comingBack?.cancel()
        comingBack = Task { [weak self] in
            // Often the next click follows right away. Blinking in between would only distract.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let self else { return }
            alphaValue = 1
            ignoresMouseEvents = false
        }
    }
    private var comingBack: Task<Void, Never>?

    /// Puts the cursor into the strip's text field, for asking without pointing at it.
    func startTyping() {
        orderFrontRegardless()
        makeKey()
        NotificationCenter.default.post(name: Self.wantsTyping, object: nil)
    }
    static let wantsTyping = Notification.Name("JarvisWantsTyping")

    /// After typing into the strip, keys would still arrive here instead of in the app in front.
    func releaseKeyboard() {
        guard isKeyWindow else { return }
        orderOut(nil)
        orderFrontRegardless()
    }
}

struct CaptionView: View {
    let assistant: Assistant
    let openSettings: () -> Void
    @State private var isHovered = false
    /// Open because the user asked for the text field, not because they point at it.
    @State private var isCalled = false
    @AppStorage("showsHistory") private var showsHistory = false
    @State private var draft = ""
    @FocusState private var isTyping: Bool

    private var isOpen: Bool { assistant.phase != .asleep || assistant.problem != nil || isHovered || isCalled || isTyping || showsHistory }

    var body: some View {
        VStack(spacing: 8) {
            if showsHistory { HistoryView(journal: assistant.journal).transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom))) }
            strip
        }
        .padding(12)
        .animation(.spring(duration: 0.32, bounce: 0.12), value: isOpen)
        .animation(.spring(duration: 0.32, bounce: 0.12), value: showsHistory)
        .animation(.easeOut(duration: 0.18), value: assistant.phase)
    }

    private var strip: some View {
        HStack(spacing: 12) {
            DropView(phase: assistant.phase, level: assistant.level)
                .frame(width: 58, height: 58)
                .contentShape(Circle())
                .onTapGesture { assistant.toggleTalking() }
                .accessibilityLabel("Jarvis, \(Self.name(of: assistant.phase))")
                .accessibilityAddTraits(.isButton)
                .help("Konuşmak için tıkla")
            if isOpen {
                UpTo(width: 420) { words }
                    // Two sentences fading through each other can't be read.
                    .transaction { $0.animation = nil }
                controls
            }
        }
        .padding(.vertical, 5)
        .padding(.leading, 6)
        .padding(.trailing, isOpen ? 14 : 6)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
        .contentShape(.rect(cornerRadius: 34))
        .gesture(WindowDragGesture())
        .onHover { isHovered = $0 }
        .onReceive(NotificationCenter.default.publisher(for: CaptionPanel.wantsTyping)) { _ in
            isCalled = true
            Task {
                // The field can only take the focus once it's there, and it appears when the strip opens.
                for _ in 0..<10 where !isTyping {
                    try? await Task.sleep(for: .milliseconds(80))
                    isTyping = true
                }
                isCalled = false
            }
        }
    }

    /// One voice at a time. The user's words are set in the system's own typeface, the assistant's in a
    /// serif, here as on the marks it draws, so it's always clear who is speaking.
    @ViewBuilder private var words: some View {
        if let problem = assistant.problem, assistant.sentence == nil {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 10) {
                    Text(problem.text).fixedSize(horizontal: false, vertical: true)
                    if problem.needsSettings { Button("Ayarları aç", action: openSettings) }
                    Button { assistant.dismissProblem() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Mesajı kapat")
                }
                .font(.system(size: 14))
                field
            }
        } else if let hearing = assistant.hearing {
            Text(hearing.isEmpty ? "Seni dinliyorum" : hearing)
                .font(.system(size: 16))
                .foregroundStyle(hearing.isEmpty ? .secondary : .primary)
                .lineLimit(3).truncationMode(.head)
        } else if let sentence = assistant.sentence {
            Text(sentence)
                .font(.system(size: 17, weight: .medium, design: .serif))
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        } else if let action = assistant.action {
            Text(action).font(.system(size: 15)).foregroundStyle(.secondary)
        } else if assistant.isThinking {
            Text(assistant.journal.entries.last { $0.speaker == .user }?.text ?? "Düşünüyor")
                .font(.system(size: 15)).foregroundStyle(.secondary).lineLimit(2)
        } else {
            field
        }
    }

    private var field: some View {
        TextField(assistant.phase == .listening ? "Seni dinliyorum" : "Jarvis'e yaz", text: $draft)
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .focused($isTyping)
            .frame(minWidth: 230)
            .onSubmit {
                assistant.ask(draft)
                draft = ""
                isTyping = false
            }
    }

    @ViewBuilder private var controls: some View {
        if assistant.isBusy {
            Button { assistant.stop() } label: {
                Label("Durdur", systemImage: "stop.fill").labelStyle(.titleAndIcon)
            }
            .buttonStyle(StopStyle(isUrgent: assistant.isInControl))
            .help("Esc tuşu da durdurur")
        } else if isHovered || showsHistory {
            HStack(spacing: 2) {
                toggle("Mikrofon", on: "mic.fill", off: "mic.slash", assistant.isMicrophoneOn) { assistant.setMicrophone(on: !assistant.isMicrophoneOn) }
                toggle("Ekranı izle", on: "eye.fill", off: "eye", assistant.isWatching) { assistant.watch(!assistant.isWatching) }
                toggle("Konuşma geçmişi", on: "text.bubble.fill", off: "text.bubble", showsHistory) { showsHistory.toggle() }
                Button(action: openSettings) {
                    Image(systemName: "gearshape").font(.system(size: 14)).frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Ayarlar").accessibilityLabel("Ayarlar")
            }
        }
    }

    private func toggle(_ name: String, on: String, off: String, _ isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isOn ? on : off).font(.system(size: 14)).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? .primary : .secondary)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityValue(isOn ? "açık" : "kapalı")
    }

    static func name(of phase: Assistant.Phase) -> String {
        switch phase {
        case .asleep: "bekliyor"
        case .listening: "dinliyor"
        case .thinking: "düşünüyor"
        case .speaking: "konuşuyor"
        case .acting: "bilgisayarı kullanıyor"
        }
    }
}

/// Red only while the assistant has the mouse and keyboard, when it matters most.
private struct StopStyle: ButtonStyle {
    let isUrgent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isUrgent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isUrgent ? AnyShapeStyle(Ink.madder) : AnyShapeStyle(.quaternary), in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}

/// As wide as its content, but no wider than a limit; beyond that the content wraps.
nonisolated struct UpTo: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let natural = content.sizeThatFits(.unspecified)
        return natural.width <= width ? natural : content.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

private struct HistoryView: View {
    let journal: Journal

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 9) {
                if journal.entries.isEmpty {
                    Text("Henüz konuşmadık. \"Jarvis\" diye seslen ya da aşağıya yaz.").foregroundStyle(.secondary)
                }
                ForEach(journal.entries) { entry in
                    switch entry.speaker {
                    case .user: Text(entry.text).font(.system(size: 14)).padding(.leading, 40).frame(maxWidth: .infinity, alignment: .trailing).multilineTextAlignment(.trailing)
                    case .assistant: Text(entry.text).font(.system(size: 15, design: .serif)).padding(.trailing, 40)
                    case .action: Label(entry.text, systemImage: "cursorarrow").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }
            .textSelection(.enabled)
            .padding(18)
        }
        .defaultScrollAnchor(.bottom)
        .frame(width: 520)
        .frame(maxHeight: 330)
        .fixedSize(horizontal: false, vertical: true)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
}
