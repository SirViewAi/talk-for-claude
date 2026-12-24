import AppKit
import JarvisCore

/// Events we create carry this mark, so the user's own mouse and keyboard can be told apart from ours.
nonisolated let syntheticEventMark: Int64 = 0x4A52_5653

extension CGEventSource {
    static func marked() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.userData = syntheticEventMark
        // The system can ignore the real keyboard for a moment after a synthetic event. The user has to
        // be able to press Escape at any time.
        source?.localEventsSuppressionInterval = 0
        return source
    }
}

extension Modifiers {
    var flags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.command) { flags.insert(.maskCommand) }
        if contains(.shift) { flags.insert(.maskShift) }
        if contains(.option) { flags.insert(.maskAlternate) }
        if contains(.control) { flags.insert(.maskControl) }
        if contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }
}

struct InputError: LocalizedError {
    let errorDescription: String?
}

/// Moves and clicks the real pointer. Every position is a global point and may be fractional, which on
/// a Retina display addresses single physical pixels.
final class Mouse {
    enum Button {
        case left, right, middle

        var number: CGMouseButton { switch self { case .left: .left; case .right: .right; case .middle: .center } }
        var down: CGEventType { switch self { case .left: .leftMouseDown; case .right: .rightMouseDown; case .middle: .otherMouseDown } }
        var up: CGEventType { switch self { case .left: .leftMouseUp; case .right: .rightMouseUp; case .middle: .otherMouseUp } }
    }

    static var location: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private let source = CGEventSource.marked()
    private(set) var isPressed = false

    private func post(_ type: CGEventType, at point: CGPoint, button: Button = .left, clicks: Int = 0, modifiers: Modifiers = []) throws {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button.number) else {
            throw InputError(errorDescription: "The system refused the mouse event.")
        }
        // Always set, so a key the user happens to hold doesn't turn a click into a shortcut.
        event.flags = modifiers.flags
        if clicks > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        event.post(tap: .cghidEventTap)
    }

    /// Glides to `target` so the user can follow, then makes sure the pointer is exactly there.
    func move(to target: CGPoint, modifiers: Modifiers = []) async throws {
        let start = Self.location
        let distance = hypot(target.x - start.x, target.y - start.y)
        let type: CGEventType = isPressed ? .leftMouseDragged : .mouseMoved
        let steps = Int(min(0.32, 0.06 + distance / 6000) * 120)
        if distance > 2 {
            for step in 1..<max(steps, 2) {
                let t = Double(step) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                try post(type, at: CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased), modifiers: modifiers)
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        try post(type, at: target, modifiers: modifiers)
        for _ in 0..<20 {
            let now = Self.location
            if abs(now.x - target.x) < 0.51 && abs(now.y - target.y) < 0.51 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw InputError(errorDescription: "The pointer did not reach the target. The user may be moving the mouse.")
    }

    /// `check` gets the spot right before the button goes down, and can stop that by throwing.
    func click(
        _ button: Button = .left, count: Int = 1, at point: CGPoint? = nil, modifiers: Modifiers = [], check: (CGPoint) throws -> Void = { _ in }
    ) async throws {
        if let point { try await move(to: point, modifiers: modifiers) }
        let spot = point ?? Self.location
        // Menus and web pages need to see the pointer arrive before the press.
        try await Task.sleep(for: .milliseconds(40))
        try check(spot)
        for number in 1...count {
            try post(button.down, at: spot, button: button, clicks: number, modifiers: modifiers)
            try? await Task.sleep(for: .milliseconds(25))
            try post(button.up, at: spot, button: button, clicks: number, modifiers: modifiers)
            if number < count { try await Task.sleep(for: .milliseconds(50)) }
        }
    }

    func press() throws {
        try Task.checkCancellation()
        try post(.leftMouseDown, at: Self.location, clicks: 1)
        isPressed = true
    }

    func release() throws {
        try post(.leftMouseUp, at: Self.location, clicks: 1)
        isPressed = false
    }

    func drag(from start: CGPoint, to end: CGPoint, modifiers: Modifiers = [], check: (CGPoint) throws -> Void = { _ in }) async throws {
        try await move(to: start, modifiers: modifiers)
        try await Task.sleep(for: .milliseconds(60))
        try check(start)
        try post(.leftMouseDown, at: start, clicks: 1, modifiers: modifiers)
        isPressed = true
        defer { giveUpDrag() }
        // Drags only start in many apps after a short hold.
        try await Task.sleep(for: .milliseconds(120))
        try await move(to: end, modifiers: modifiers)
        try await Task.sleep(for: .milliseconds(120))
        try post(.leftMouseUp, at: end, clicks: 1, modifiers: modifiers)
        isPressed = false
    }

    /// Scrolls by wheel clicks. Positive `down` moves further into the document, whatever the user's
    /// "natural scrolling" setting is.
    func scroll(down: Int, right: Int, modifiers: Modifiers = []) async throws {
        let stepsPerClick = 4
        let pixelsPerStep = 25
        let clicks = max(abs(down), abs(right))
        for _ in 0..<(clicks * stepsPerClick) {
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                wheel1: Int32(-down.signum() * pixelsPerStep), wheel2: Int32(-right.signum() * pixelsPerStep), wheel3: 0)
            else { throw InputError(errorDescription: "The system refused the scroll event.") }
            event.flags = modifiers.flags
            event.post(tap: .cghidEventTap)
            try await Task.sleep(for: .milliseconds(9))
        }
    }

    /// Lets go of a button still held because an action was cut short.
    func releaseAll() { giveUpDrag() }

    /// Escape first: letting go in the middle of a drag would drop a file wherever the pointer happens to be.
    private func giveUpDrag() {
        guard isPressed else { return }
        HotKey.ownEscape = .now
        for isDown in [true, false] { CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: isDown)?.post(tap: .cghidEventTap) }
        try? release()
    }
}
