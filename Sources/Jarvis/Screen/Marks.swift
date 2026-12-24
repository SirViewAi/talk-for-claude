import JarvisCore
import SwiftUI

/// Something drawn over the screen to point at a place.
nonisolated struct Mark: Identifiable, Equatable, Sendable {
    enum Shape: String, CaseIterable, Sendable { case circle, box, arrow, spotlight }

    let id = UUID()
    let display: CGDirectDisplayID
    let shape: Shape
    /// In points, from the top left of the monitor.
    let rect: CGRect
    let label: String?
}

/// Everything currently drawn over the monitors.
@Observable final class MarkBoard {
    private(set) var marks: [Mark] = []
    /// The monitor the assistant is operating, which gets a coloured edge so it's never a surprise.
    var controlled: CGDirectDisplayID? { didSet { if controlled != oldValue { panels.sync() } } }

    @ObservationIgnored private lazy var panels = OverlayPanels(board: self)
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var clicks: Any?

    func show(_ new: [Mark], replacing: Bool) {
        withAnimation(.easeOut(duration: 0.2)) { marks = (replacing ? [] : marks) + new }
        expiry?.cancel()
        panels.sync()
        if clicks == nil {
            clicks = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
                MainActor.assumeIsolated { self?.clicked(at: Mouse.location) }
            }
        }
    }

    func clear() {
        expiry?.cancel()
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        withAnimation(.easeIn(duration: 0.3)) { marks = [] }
        panels.syncAfterFade()
    }

    /// Once they have clicked where a mark points, it has done its job.
    private func clicked(at point: CGPoint) {
        let displays = Displays.all
        let left = marks.filter { mark in
            guard let bounds = displays.first(where: { $0.id == mark.display })?.bounds else { return false }
            return !mark.rect.offsetBy(dx: bounds.minX, dy: bounds.minY).insetBy(dx: -6, dy: -6).contains(point)
        }
        if left.isEmpty { clear() } else if left.count < marks.count { withAnimation(.easeIn(duration: 0.3)) { marks = left } }
    }

    /// Starts the countdown once the assistant has finished talking about the marks.
    func fade(after seconds: Double) {
        guard !marks.isEmpty else { return }
        expiry?.cancel()
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.clear() }
        }
    }

    var needsPanels: Set<CGDirectDisplayID> { Set(marks.map(\.display) + [controlled].compactMap(\.self)) }
}

/// One transparent window per monitor that lets every click through.
private final class OverlayPanels {
    private unowned let board: MarkBoard
    private var panels: [CGDirectDisplayID: NSPanel] = [:]

    init(board: MarkBoard) {
        self.board = board
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    private func rebuild() {
        panels.values.forEach { $0.orderOut(nil) }
        panels = [:]
        sync()
    }

    func sync() {
        let needed = board.needsPanels
        for screen in NSScreen.screens where needed.contains(screen.displayID) {
            let panel = panels[screen.displayID] ?? make(for: screen)
            panels[screen.displayID] = panel
            panel.setFrame(screen.frame, display: false)
            panel.orderFrontRegardless()
        }
        for (display, panel) in panels where !needed.contains(display) { panel.orderOut(nil) }
    }

    func syncAfterFade() {
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            sync()
        }
    }

    private func make(for screen: NSScreen) -> NSPanel {
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: OverlayView(display: screen.displayID, board: board))
        return panel
    }
}

private struct OverlayView: View {
    let display: CGDirectDisplayID
    let board: MarkBoard

    var body: some View {
        GeometryReader { space in
            let marks = board.marks.filter { $0.display == display }
            ZStack(alignment: .topLeading) {
                let lit = marks.filter { $0.shape == .spotlight }
                if !lit.isEmpty {
                    Shade(openings: lit.map { $0.rect.insetBy(dx: -8, dy: -8) })
                        .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                        .transition(.opacity)
                }
                ForEach(marks) { mark in
                    MarkView(mark: mark, space: space.size).transition(.opacity)
                }
                if board.controlled == display {
                    Rectangle().strokeBorder(Ink.madder, lineWidth: 3).transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.25), value: board.controlled)
        }
        .ignoresSafeArea()
    }
}

private struct MarkView: View {
    let mark: Mark
    let space: CGSize
    @State private var drawn: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let path = Stroke(mark: mark, space: space)
        ZStack(alignment: .topLeading) {
            if mark.shape != .spotlight {
                // A white edge around the ink keeps it visible on red, dark and busy backgrounds alike.
                path.trim(from: 0, to: drawn).stroke(.white, style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round))
                path.trim(from: 0, to: drawn).stroke(Ink.madder, style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
            }
            if let label = mark.label, !label.isEmpty {
                LabelView(text: label, anchor: mark.rect, space: space, shape: mark.shape).opacity(drawn)
            }
        }
        .shadow(color: .black.opacity(0.35), radius: 5, y: 1)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) { drawn = 1 }
        }
    }
}

private struct LabelView: View {
    let text: String
    let anchor: CGRect
    let space: CGSize
    let shape: Mark.Shape
    @State private var size = CGSize.zero

    var body: some View {
        UpTo(width: 320) {
            Text(text)
                .font(.system(size: 17, weight: .medium, design: .serif))
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Ink.madder, in: RoundedRectangle(cornerRadius: 7))
        }
        .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
        .offset(x: origin.x, y: origin.y)
    }

    /// Next to the mark, on whichever side has room, and never off the screen.
    private var origin: CGPoint {
        let gap: CGFloat = 16
        let tail = shape == .arrow ? Stroke.arrowTail(to: anchor, in: space) : nil
        var x = (tail?.x ?? anchor.midX) - size.width / 2
        var y = anchor.minY - gap - size.height
        if let tail {
            y = tail.y < anchor.midY ? tail.y - size.height - 6 : tail.y + 6
        } else if y < 8 {
            y = anchor.maxY + gap
            if y + size.height > space.height - 8 {
                // Tall marks leave room only at the side.
                y = anchor.midY - size.height / 2
                x = anchor.maxX + gap + size.width < space.width ? anchor.maxX + gap : anchor.minX - gap - size.width
            }
        }
        return CGPoint(x: min(max(x, 8), max(space.width - size.width - 8, 8)), y: min(max(y, 8), max(space.height - size.height - 8, 8)))
    }
}

/// The marks themselves, drawn the way a person circles something: slightly uneven, overshooting the start.
nonisolated private struct Stroke: Shape {
    let mark: Mark
    let space: CGSize

    static func arrowTail(to rect: CGRect, in space: CGSize) -> CGPoint {
        // Come from the side with more room, so the arrow and its label stay on screen.
        let length: CGFloat = 130
        let dx: CGFloat = rect.midX > space.width / 2 ? -1 : 1
        let dy: CGFloat = rect.midY > space.height / 2 ? -1 : 1
        return CGPoint(x: rect.midX + dx * (rect.width / 2 + length * 0.8), y: rect.midY + dy * (rect.height / 2 + length * 0.7))
    }

    func path(in _: CGRect) -> Path {
        switch mark.shape {
        case .circle: circle
        case .box: Path(roundedRect: mark.rect.insetBy(dx: -5, dy: -5).intersection(CGRect(origin: .zero, size: space).insetBy(dx: 5, dy: 5)), cornerRadius: 6)
        case .arrow: arrow
        case .spotlight: Path()
        }
    }

    private var circle: Path {
        // An ellipse through the corners would be far too big; this one just clears a typical control.
        let rx = mark.rect.width / 2 * 1.18 + 10, ry = mark.rect.height / 2 * 1.25 + 10
        var path = Path()
        let start = -2.2, sweep = 2 * Double.pi + 0.45
        for step in 0...72 {
            let t = Double(step) / 72
            let angle = start + sweep * t
            let wobble = 1 + 0.018 * sin(angle * 3 + 0.8) + 0.05 * (t - 0.5)
            let point = CGPoint(x: mark.rect.midX + rx * cos(angle) * wobble, y: mark.rect.midY + ry * sin(angle) * wobble)
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    private var arrow: Path {
        let tail = Self.arrowTail(to: mark.rect, in: space)
        let centre = CGPoint(x: mark.rect.midX, y: mark.rect.midY)
        // Stop at the edge of the target instead of covering it.
        let dx = tail.x - centre.x, dy = tail.y - centre.y
        let reach = min(abs(dx) > 0.1 ? (mark.rect.width / 2 + 9) / abs(dx) : 1, abs(dy) > 0.1 ? (mark.rect.height / 2 + 9) / abs(dy) : 1)
        let tip = CGPoint(x: centre.x + dx * min(reach, 0.8), y: centre.y + dy * min(reach, 0.8))
        let bend = CGPoint(x: (tail.x + tip.x) / 2 + (tip.y - tail.y) * 0.18, y: (tail.y + tip.y) / 2 - (tip.x - tail.x) * 0.18)
        let heading = atan2(tip.y - bend.y, tip.x - bend.x)
        var path = Path()
        path.move(to: tail)
        path.addQuadCurve(to: tip, control: bend)
        for side in [-1.0, 1.0] {
            path.move(to: tip)
            path.addLine(to: CGPoint(x: tip.x - 20 * cos(heading + side * 0.5), y: tip.y - 20 * sin(heading + side * 0.5)))
        }
        return path
    }
}

nonisolated private struct Shade: Shape {
    let openings: [CGRect]

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        for opening in openings { path.addRoundedRect(in: opening, cornerSize: CGSize(width: 10, height: 10)) }
        return path
    }
}
