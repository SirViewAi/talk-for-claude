import AppKit

/// Notices when the user touches the real mouse or keyboard while the assistant is using them.
/// The user always wins.
final class UserInput {
    enum Interruption { case escape, tookOver }

    var onInterruption: ((Interruption) -> Void)?
    /// Whether any use of the mouse or keyboard counts. Escape always does.
    var isGuarding = false { didSet { travel = [] } }

    /// Off while nothing is going on, so ordinary mouse movement costs nothing.
    var isOn = false {
        didSet {
            guard isOn != oldValue || tap == nil else { return }
            if isOn && tap == nil { start() }
            if let tap { CGEvent.tapEnable(tap: tap, enable: isOn) }
        }
    }

    private var tap: CFMachPort?
    private var travel: [(time: ContinuousClock.Instant, distance: Double)] = []

    /// Does nothing until macOS allows it (Accessibility permission).
    private func start() {
        let events: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved, .leftMouseDragged, .scrollWheel]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            if let context {
                // The tap is attached to the main run loop, so this always runs on the main thread.
                MainActor.assumeIsolated {
                    Unmanaged<UserInput>.fromOpaque(context).takeUnretainedValue().handle(type, event)
                }
            }
            return Unmanaged.passUnretained(event)
        }
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, isOn { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != syntheticEventMark else { return }
        switch type {
        case .keyDown:
            if event.getIntegerValueField(.keyboardEventKeycode) == 53 {
                onInterruption?(.escape)
            } else if isGuarding {
                onInterruption?(.tookOver)
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if isGuarding { onInterruption?(.tookOver) }
        case .scrollWheel:
            // A page can go on rolling after the fingers have left the trackpad. That isn't a new touch.
            guard event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0 else { return }
            moved(event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1), event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2))
        default:
            moved(event.getDoubleValueField(.mouseEventDeltaX), event.getDoubleValueField(.mouseEventDeltaY))
        }
    }

    /// A nudged desk moves the mouse a little; a hand on it moves it a lot.
    private func moved(_ x: Double, _ y: Double) {
        guard isGuarding else { return }
        let now = ContinuousClock.now
        travel.append((now, hypot(x, y)))
        travel.removeAll { now - $0.time > .milliseconds(400) }
        if travel.reduce(0, { $0 + $1.distance }) > 90 {
            travel = []
            onInterruption?(.tookOver)
        }
    }
}
