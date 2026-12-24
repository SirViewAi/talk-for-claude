import AppKit
import ApplicationServices
import JarvisCore

/// An ordinary window that is on screen now. `frame` is in global points.
struct Window {
    let processID: pid_t
    let app: String
    let title: String
    let frame: CGRect
}

enum Windows {
    /// Front to back, on all monitors, without our own.
    static var all: [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.compactMap { info in
            guard info[kCGWindowLayer] as? Int == 0, let pid = info[kCGWindowOwnerPID] as? pid_t, pid != getpid(),
                let bounds = info[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                frame.width >= 40, frame.height >= 40, info[kCGWindowAlpha] as? Double ?? 1 > 0
            else { return nil }
            return Window(
                processID: pid, app: info[kCGWindowOwnerName] as? String ?? "?", title: info[kCGWindowName] as? String ?? "", frame: frame)
        }
    }

    static var front: Window? {
        let active = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let all = all
        return all.first { $0.processID == active } ?? all.first
    }

    enum Area: String, CaseIterable { case full, left, right, top, bottom, center }

    /// Moves an app's front window to a monitor and sizes it.
    static func place(_ processID: pid_t, on display: Display, area: Area) async throws {
        let app = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(app, 2)
        guard let window: AXUIElement = app.attribute(kAXFocusedWindowAttribute) ?? app.attribute(kAXMainWindowAttribute)
            ?? (app.attribute(kAXWindowsAttribute) as [AXUIElement]?)?.first
        else { throw InputError(errorDescription: "That app has no window that can be moved.") }
        // Otherwise the short limit set for quick questions applies, which is one for the whole process.
        AXUIElementSetMessagingTimeout(window, 2)

        if window.attribute("AXFullScreen") == true {
            window.set("AXFullScreen", kCFBooleanFalse)
            try await Task.sleep(for: .milliseconds(1100))
        }
        let space = display.workArea
        var frame = space
        switch area {
        case .full: break
        case .left: frame.size.width /= 2
        case .right: frame.size.width /= 2; frame.origin.x += frame.width
        case .top: frame.size.height /= 2
        case .bottom: frame.size.height /= 2; frame.origin.y += frame.height
        case .center:
            let size: CGSize = window.size ?? CGSize(width: space.width * 0.7, height: space.height * 0.8)
            frame.size = CGSize(width: min(size.width, space.width), height: min(size.height, space.height))
            frame.origin = CGPoint(x: space.midX - frame.width / 2, y: space.midY - frame.height / 2)
        }
        // A window can't be larger than the monitor it is on, so it has to arrive before it can grow, and
        // growing can push it off again.
        window.setPosition(frame.origin)
        window.setSize(frame.size)
        window.setPosition(frame.origin)
        try await Task.sleep(for: .milliseconds(150))
        guard let position = window.position, abs(position.x - frame.minX) < 60, abs(position.y - frame.minY) < 60 else {
            throw InputError(errorDescription: "The app didn't let its window be moved.")
        }
    }
}

/// Which windows lie where, to notice when something else has come up at a spot.
struct Surface {
    private struct Pane: Equatable {
        let id: CGWindowID
        let app: String
        let processID: pid_t
        let isOrdinary: Bool
        let frame: CGRect
    }

    /// Front to back. Ours are left out because they make way for a click, and the window server's because
    /// the pointer itself is one of them.
    private let panes: [Pane]

    static var now: Surface {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return Surface(panes: list.compactMap { info in
            guard let id = info[kCGWindowNumber] as? CGWindowID, let processID = info[kCGWindowOwnerPID] as? pid_t, processID != getpid(),
                info[kCGWindowAlpha] as? Double ?? 1 > 0,
                let bounds = info[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            let app = info[kCGWindowOwnerName] as? String ?? "?"
            return app == "Window Server" ? nil : Pane(id: id, app: app, processID: processID, isOrdinary: info[kCGWindowLayer] as? Int == 0, frame: frame)
        })
    }

    /// What lies at a spot, down to the first ordinary window. Some apps keep an invisible one above all others.
    private func stack(at spot: CGPoint) -> ArraySlice<Pane> {
        let here = panes.filter { $0.frame.contains(spot) }
        guard let last = here.firstIndex(where: \.isOrdinary) ?? here.indices.last else { return [] }
        return here[...last]
    }

    /// The apps a click at a spot can reach.
    func owners(at spot: CGPoint) -> Set<pid_t> { Set(stack(at: spot).map(\.processID)) }

    /// The app that is on top at a spot in a newer picture, unless everything there is as it was in this one.
    func change(at spot: CGPoint, in newer: Surface) -> String? {
        let now = newer.stack(at: spot)
        return now == stack(at: spot) ? nil : now.first?.app ?? "the desktop"
    }
}

extension AXUIElement {
    func attribute<T>(_ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    func set(_ name: String, _ value: CFTypeRef) { AXUIElementSetAttributeValue(self, name as CFString, value) }

    private func value<T: BitwiseCopyable>(_ name: String, _ type: AXValueType, _ empty: T) -> T? {
        guard let wrapped: AXValue = attribute(name) else { return nil }
        var result = empty
        return AXValueGetValue(wrapped, type, &result) ? result : nil
    }

    var position: CGPoint? { value(kAXPositionAttribute, .cgPoint, .zero) }
    var size: CGSize? { value(kAXSizeAttribute, .cgSize, .zero) }

    func setPosition(_ point: CGPoint) {
        var point = point
        if let value = AXValueCreate(.cgPoint, &point) { set(kAXPositionAttribute, value) }
    }

    func setSize(_ size: CGSize) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) { set(kAXSizeAttribute, value) }
    }
}

enum Interface {
    /// Whether the keyboard focus is in a password field.
    static var isPasswordFocused: Bool {
        // Browsers don't always describe their fields, but they do turn on secure input for passwords.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        if let holder = session?["kCGSSessionSecureInputPID"] as? pid_t, holder == NSWorkspace.shared.frontmostApplication?.processIdentifier { return true }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        guard let focused: AXUIElement = system.attribute(kAXFocusedUIElementAttribute) else { return false }
        return focused.attribute(kAXSubroleAttribute) == kAXSecureTextFieldSubrole
    }

    /// The control that best matches a roughly drawn rectangle, so a mark can sit exactly on it.
    static func control(near rect: CGRect) -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.4)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(rect.midX), Float(rect.midY), &found) == .success, var element = found
        else { return nil }
        var best: (frame: CGRect, overlap: Double)?
        // The deepest element can be a bit of text inside the button that was meant, so look upwards too.
        for _ in 0..<5 {
            if let origin = element.position, let size = element.size, size.width > 2, size.height > 2 {
                let frame = CGRect(origin: origin, size: size)
                let shared = frame.intersection(rect)
                let sharedArea = shared.isNull ? 0 : shared.width * shared.height
                let overlap = sharedArea / (frame.width * frame.height + rect.width * rect.height - sharedArea)
                if overlap > best?.overlap ?? 0 { best = (frame, overlap) }
            }
            guard let parent: AXUIElement = element.attribute(kAXParentAttribute) else { break }
            element = parent
        }
        guard let best, best.overlap >= 0.35 else { return nil }
        return best.frame
    }
}
