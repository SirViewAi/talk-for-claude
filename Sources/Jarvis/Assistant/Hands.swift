import AppKit
import Carbon.HIToolbox
import JarvisCore

/// Carries out the model's tool calls on the real Mac.
final class Hands {
    struct Outcome {
        var content: [JSON]
        var isError = false

        static func text(_ text: String) -> Outcome { Outcome(content: [["type": "text", "text": .string(text)]]) }
        static func failure(_ text: String) -> Outcome { Outcome(content: [["type": "text", "text": .string(text)]], isError: true) }
    }

    struct BadInput: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    let marks: MarkBoard
    /// Why the running calls were cancelled, in the words the model gets to read.
    var stopReason = "The user stopped you."
    /// Set by the assistant: whether the user lets it look at the screen right now.
    var maySee: () -> Bool = { true }
    var onWatch: (Bool, String?) -> Void = { _, _ in }
    /// Set by the assistant: changes to itself. Returns what came of it, in words for the model.
    var onAdjust: (String) -> String? = { _ in nil }
    let reminders = Reminders()
    /// Called with the spot of every click and scroll, so our own windows can get out of the way.
    var beforeClick: (CGPoint) async -> Void = { _ in }
    /// Called when an action is over and nothing is held any more.
    var afterAction: () -> Void = {}

    private(set) var activeDisplayID: CGDirectDisplayID?
    private let mouse = Mouse()
    private let keyboard = Keyboard()
    private var lastChange: ContinuousClock.Instant?
    /// The app the keyboard belongs to: the one in front when the model last looked, or the one it has opened
    /// since. Nil right after an action that may have brought another one forward.
    private var typingInto: NSRunningApplication?
    /// Who may be in front after such actions without a surprise: the app that was there before, and whatever
    /// was clicked.
    private var mayBeFront: Set<pid_t> = []
    /// The windows as they lay when the model last looked. Nil right after an action that may have moved them.
    private var seenSurface: Surface?
    /// The monitor as it was in the model's latest screenshot, which is what its coordinates refer to.
    private var seenMap: ScreenMap?

    init(marks: MarkBoard) { self.marks = marks }

    /// The monitor being worked on; the main one until another is chosen or when that one is gone.
    var activeDisplay: Display? {
        let all = Displays.all
        return all.first { $0.id == activeDisplayID } ?? all.first
    }

    func activate(_ display: Display?) { if let display { activeDisplayID = display.id } }

    /// Takes the screen as it is now for what the model knows about, without showing it a picture.
    func noteScreen() {
        noteFront()
        seenSurface = .now
    }

    private func noteFront() {
        let front = NSWorkspace.shared.frontmostApplication
        typingInto = isOffLimits(front) ? nil : front
    }

    /// Nothing is ever typed into our own windows: they aren't in the pictures the model gets. Only the
    /// self-check, which has nothing but a window of its own to type into, allows it.
    var sparesOwnWindows = true
    private func isOffLimits(_ app: NSRunningApplication?) -> Bool { sparesOwnWindows && app?.processIdentifier == getpid() }

    func releaseAll() {
        mouse.releaseAll()
        keyboard.releaseAll()
        afterAction()
    }

    // MARK: What a call is

    /// Whether a call needs the mouse or the keyboard for itself, so that a touch by the user means "stop".
    /// Opening an app or turning up the volume gets in nobody's way.
    static func needsHands(_ call: ToolCall) -> Bool {
        if call.name == "key", case .media = call.input["text"]?.string.flatMap({ try? KeyCombo($0) })?.key { return false }
        return takesControl(call) && !["open_app", "quit_app", "open_url", "place_window"].contains(call.name)
    }

    /// Whether a call takes over the mouse, the keyboard or the windows, as opposed to only looking.
    static func takesControl(_ call: ToolCall) -> Bool {
        call.toolset == "computer"
            ? !["screenshot", "zoom", "cursor_position", "wait"].contains(call.name)
            : ["open_app", "quit_app", "open_url", "place_window", "move_cursor_by"].contains(call.name)
    }

    /// Whether a call can bring another app to the front, so that the keyboard then belongs to that one.
    private static func movesFocus(_ call: ToolCall) -> Bool {
        switch call.name {
        case "mouse_move", "move_cursor_by", "scroll", "type": false
        // cmd+tab, cmd+space, ctrl+arrow and the like.
        case "key", "hold_key": call.input["text"]?.string.flatMap { try? KeyCombo($0) }?.modifiers.isSubset(of: .shift) == false
        default: takesControl(call)
        }
    }

    /// Waits until the last click or shortcut has brought forward whatever it was going to. If that is what the
    /// model could expect, the keyboard belongs to it now.
    private func settleFront() async {
        var front = NSWorkspace.shared.frontmostApplication
        let begin = ContinuousClock.now
        var since = begin
        while since.duration(to: .now) < .milliseconds(300), begin.duration(to: .now) < .seconds(2) {
            guard (try? await Task.sleep(for: .milliseconds(30))) != nil else { return }
            let now = NSWorkspace.shared.frontmostApplication
            if now != front { (front, since) = (now, .now) }
        }
        if typingInto == nil, let front, mayBeFront.contains(front.processIdentifier) { typingInto = front }
    }

    /// Whether a call presses keys that end up in the app in front. Volume and playback keys don't.
    private static func types(_ call: ToolCall) -> Bool {
        guard ["type", "key", "hold_key"].contains(call.name) else { return false }
        if case .media = call.input["text"]?.string.flatMap({ try? KeyCombo($0) })?.key, call.name != "type" { return false }
        return true
    }

    /// The app that has come forward without the model knowing. Keys pressed now would end up there.
    private func intruder() async -> String? {
        // Our own windows leave as soon as control begins.
        if typingInto == nil || isOffLimits(NSWorkspace.shared.frontmostApplication) { await settleFront() }
        let front = NSWorkspace.shared.frontmostApplication
        return front != nil && front == typingInto ? nil : front?.localizedName ?? "another app"
    }

    private var lookFirst: String { maySee() ? "Take a screenshot first." : "Bring the right app to the front with open_app first." }

    /// What the user sees while a call runs.
    static func caption(_ call: ToolCall) -> String {
        let name = call.input["name"]?.string ?? call.input["app"]?.string ?? ""
        return switch call.name {
        case "screenshot", "list_windows": "Ekrana bakıyor"
        case "zoom": "Yakından bakıyor"
        case "left_click", "double_click", "triple_click", "middle_click", "left_mouse_down", "left_mouse_up": "Tıklıyor"
        case "right_click": "Sağ tıklıyor"
        case "left_click_drag": "Sürüklüyor"
        case "mouse_move", "move_cursor_by", "cursor_position": "İmleci taşıyor"
        case "scroll": "Kaydırıyor"
        case "type": "Yazıyor"
        case "key", "hold_key": "\(call.input["text"]?.string.flatMap { try? KeyCombo($0) }?.symbols ?? "Bir tuşa") basıyor"
        case "wait": "Bekliyor"
        case "open_app": "\(name) açılıyor"
        case "quit_app": "\(name) kapatılıyor"
        case "open_url": "Sayfa açılıyor"
        case "switch_display": "\(call.input["display"]?.int ?? 0). ekrana geçiyor"
        case "place_window": "\(name) penceresini taşıyor"
        case "mark_screen": "Ekranda gösteriyor"
        case "watch_screen": call.input["on"]?.bool == false ? "İzlemeyi bırakıyor" : "İzlemeye başlıyor"
        case "remind": call.input["action"]?.string == "add" ? "Hatırlatma kuruyor" : "Hatırlatmalara bakıyor"
        default: "Çalışıyor"
        }
    }

    // MARK: Running

    /// Runs the calls of one reply in order and answers every one of them. After a failure the rest are
    /// skipped, because they were planned on the assumption that it would work. `takeControl` is called
    /// before each one that needs the mouse or the keyboard.
    func run(_ calls: [ToolCall], takeControl: () -> Void, onStart: (ToolCall) -> Void) async -> [JSON] {
        var results: [JSON] = []
        var failed = false
        for call in calls {
            var outcome: Outcome
            if !failed, !Task.isCancelled, Self.needsHands(call) { takeControl() }
            if failed {
                // The wording the API documents for skipped actions.
                outcome = .failure("Not executed: an earlier computer action in this turn failed.")
            } else if Task.isCancelled {
                outcome = .failure("Not executed. \(stopReason)")
                failed = true
            } else if Self.types(call), let other = await intruder() {
                outcome = .failure("Nothing was typed: \(other) has come to the front since you last looked. \(lookFirst)")
                failed = true
            } else if Task.isCancelled {
                outcome = .failure("Not executed. \(stopReason)")
                failed = true
            } else {
                onStart(call)
                if Self.movesFocus(call), let typingInto { mayBeFront = [typingInto.processIdentifier] }
                outcome = await perform(call)
                failed = outcome.isError
                if Self.movesFocus(call) {
                    // These know which app they have brought forward.
                    if !["open_app", "open_url", "place_window"].contains(call.name) { typingInto = nil }
                    seenSurface = nil
                }
            }
            if call == calls.last, !outcome.isError, Self.takesControl(call), !Task.isCancelled, let view = try? await look() {
                // Shows what came of it without another round trip.
                outcome.content += view
            }
            var result: JSON = ["type": "tool_result", "tool_use_id": .string(call.id)]
            if let toolset = call.toolset { result["toolset_name"] = .string(toolset) }
            result["content"] = .array(outcome.content)
            if outcome.isError { result["is_error"] = true }
            results.append(result)
        }
        // The next reply is seconds away. Whatever comes up until then is news to the model.
        if typingInto == nil, !Task.isCancelled { await settleFront() }
        if seenSurface == nil { seenSurface = .now }
        return results
    }

    private func perform(_ call: ToolCall) async -> Outcome {
        defer { if !mouse.isPressed { afterAction() } }
        do {
            if Self.takesControl(call), !["open_app", "quit_app", "open_url"].contains(call.name), !AXIsProcessTrusted() {
                throw BadInput("Jarvis has no Accessibility permission, so it can't use the mouse or keyboard or move windows; opening and quitting apps works. The user can allow it in System Settings > Privacy & Security > Accessibility.")
            }
            let outcome = try await call.toolset == "computer" ? computer(call) : own(call)
            if Self.takesControl(call) { lastChange = .now }
            Log.note("\(call.name) ok")
            return outcome
        } catch is CancellationError {
            releaseAll()
            return .failure("Interrupted. \(stopReason)")
        } catch {
            releaseAll()
            Log.note("\(call.name) failed (\(type(of: error)))")
            return .failure("Error: \(error.localizedDescription)")
        }
    }

    // MARK: Looking

    private func display() throws -> Display {
        guard let display = activeDisplay else { throw BadInput("No display is connected.") }
        return display
    }

    /// The active display, once it has stopped moving after the last action.
    func look() async throws -> [JSON] {
        guard maySee() else { throw BadInput("The user has turned off screen access for you. Ask them to turn it on if you need to see.") }
        let display = try display()
        if let lastChange {
            try await Task.sleep(until: lastChange + .milliseconds(250))
            var previous = try await ScreenCapture.thumbnail(of: display)
            while lastChange.duration(to: .now) < .milliseconds(1600) {
                try await Task.sleep(for: .milliseconds(80))
                let next = try await ScreenCapture.thumbnail(of: display)
                if ScreenCapture.difference(previous, next) < 0.01 { break }
                previous = next
            }
            self.lastChange = nil
        }
        // Before the picture: what comes up in between then counts as unseen.
        noteScreen()
        let keyboard = typingInto?.localizedName ?? "no app"
        let place = Windows.front.flatMap { Displays.showing($0.frame) }.map { $0 == display ? "" : ", on display \($0.number)" } ?? ""
        let image = try await ScreenCapture.shot(of: display)
        // They may have switched it off in the meantime.
        guard maySee() else { throw BadInput("The user has turned off screen access for you.") }
        seenMap = display.map
        // The picture may show another monitor than the one that typed text would go to.
        return [["type": "text", "text": .string("Display \(display.number), \(display.name). Keys go to \(keyboard)\(place).")], await ScreenCapture.block(for: image)]
    }

    // MARK: Anthropic's computer actions

    private func point(_ value: JSON?, in display: Display) throws -> CGPoint? {
        guard let value else { return nil }
        guard let pair = value.array, pair.count == 2, let x = pair[0].double, let y = pair[1].double else {
            throw BadInput("A coordinate must be [x, y].")
        }
        // A monitor may have been unplugged or resized meanwhile. The same numbers would land somewhere else.
        guard seenMap == display.map else {
            throw BadInput("You haven't seen display \(display.number) as it is now. Take a screenshot first.")
        }
        guard let point = display.map.global(x: x, y: y) else {
            // Not converted to whole numbers: the model can write 1e99, and that would crash.
            throw BadInput("(\(x), \(y)) is outside display \(display.number), which is \(display.map.shot.width)×\(display.map.shot.height).")
        }
        return point
    }

    private func modifiers(_ value: JSON?) throws -> Modifiers {
        guard let text = value?.string, !text.isEmpty else { return [] }
        let combo = try combo(text)
        guard combo.key == nil else { throw BadInput("Only modifier keys can be held during a mouse action, not \(text).") }
        return combo.modifiers
    }

    private func combo(_ text: String) throws -> KeyCombo {
        do { return try KeyCombo(text) } catch { throw BadInput("Unknown key: \(text)") }
    }

    private static func refusePassword() throws {
        guard !Interface.isPasswordFocused else {
            throw BadInput("A password field has the keyboard focus. Jarvis never types into those; ask the user to do it.")
        }
    }

    /// Single letters, deleting, cutting and pasting count as typing too. Other shortcuts and keys such as
    /// Return or Escape don't change what is in the field.
    private static func refusePassword(for combo: KeyCombo) throws {
        let isShortcut = !combo.modifiers.isDisjoint(with: [.command, .control])
        let changesText = switch combo.key {
        case .character(let character): !isShortcut || ["v", "x"].contains(character.lowercased())
        case .code(let code): [49, 51, 117].contains(code)
        case .media, nil: false
        }
        if changesText { try refusePassword() }
    }

    /// Refuses to press on something that has come up since the model last looked.
    private func refuseSurprise(at spot: CGPoint) throws {
        let now = Surface.now
        if let app = seenSurface?.change(at: spot, in: now) {
            throw BadInput("Nothing was pressed: what is at that spot has changed since you last looked, and \(app) is there now. Take a screenshot first.")
        }
        mayBeFront.formUnion(now.owners(at: spot))
    }

    /// Keys keep arriving for a while during long texts and held keys. Stops them when another app comes forward.
    private func stayInFront() throws {
        let now = NSWorkspace.shared.frontmostApplication
        guard now == typingInto else {
            throw BadInput("Stopped halfway: \(now?.localizedName ?? "another app") came to the front. \(lookFirst)")
        }
    }

    private func computer(_ call: ToolCall) async throws -> Outcome {
        let input = call.input
        let display = try display()
        let place = try point(input["coordinate"], in: display)

        func click(_ button: Mouse.Button, _ count: Int = 1) async throws -> Outcome {
            let held = try modifiers(input["text"])
            await beforeClick(place ?? Mouse.location)
            try await mouse.click(button, count: count, at: place, modifiers: held, check: refuseSurprise)
            return .text("OK")
        }

        switch call.name {
        case "screenshot":
            return Outcome(content: try await look())
        case "zoom":
            guard maySee() else { throw BadInput("The user has turned off screen access for you.") }
            guard let rect = display.map.localRect(region: input["region"]?.array?.compactMap(\.double) ?? []) else {
                throw BadInput("region must be [x0, y0, x1, y1] inside the \(display.map.shot.width)×\(display.map.shot.height) screenshot.")
            }
            return Outcome(content: [await ScreenCapture.block(for: try await ScreenCapture.zoom(into: rect, of: display))])
        case "left_click": return try await click(.left)
        case "right_click": return try await click(.right)
        case "middle_click": return try await click(.middle)
        case "double_click": return try await click(.left, 2)
        case "triple_click": return try await click(.left, 3)
        case "left_click_drag":
            guard let start = try point(input["start_coordinate"], in: display), let place else { throw BadInput("A drag needs start_coordinate and coordinate.") }
            let held = try modifiers(input["text"])
            await beforeClick(start)
            await beforeClick(place)
            try await mouse.drag(from: start, to: place, modifiers: held, check: refuseSurprise)
            return .text("OK")
        case "mouse_move":
            guard let place else { throw BadInput("mouse_move needs a coordinate.") }
            try await mouse.move(to: place)
            return .text("OK")
        case "left_mouse_down":
            await beforeClick(Mouse.location)
            try refuseSurprise(at: Mouse.location)
            try mouse.press()
            return .text("OK")
        case "left_mouse_up":
            try mouse.release()
            return .text("OK")
        case "cursor_position":
            let location = Mouse.location
            if let pixel = display.map.pixel(at: location) { return .text("X=\(pixel.x), Y=\(pixel.y)") }
            return .text("The pointer is on display \(Displays.containing(location)?.number ?? 0), not on the active one.")
        case "scroll":
            guard let direction = input["scroll_direction"]?.string, let amount = input["scroll_amount"]?.int, amount >= 0 else {
                throw BadInput("scroll needs scroll_direction and scroll_amount.")
            }
            let held = try modifiers(input["text"])
            await beforeClick(place ?? Mouse.location)
            if let place { try await mouse.move(to: place) }
            let clicks = min(amount, 50)
            switch direction {
            case "down": try await mouse.scroll(down: clicks, right: 0, modifiers: held)
            case "up": try await mouse.scroll(down: -clicks, right: 0, modifiers: held)
            case "right": try await mouse.scroll(down: 0, right: clicks, modifiers: held)
            case "left": try await mouse.scroll(down: 0, right: -clicks, modifiers: held)
            default: throw BadInput("Unknown scroll direction \(direction).")
            }
            return .text("OK")
        case "type":
            guard let text = input["text"]?.string else { throw BadInput("type needs text.") }
            try Self.refusePassword()
            try await keyboard.type(text) { movedFocus in
                // A web page can also turn the field into one for passwords while it's being typed into.
                if movedFocus || IsSecureEventInputEnabled() { try Self.refusePassword() }
                try stayInFront()
            }
            return .text("OK")
        case "key":
            guard let text = input["text"]?.string else { throw BadInput("key needs text.") }
            let combo = try combo(text)
            try Self.refusePassword(for: combo)
            let staysHere = !Self.movesFocus(call)
            try await keyboard.press(combo, times: min(max(input["repeat"]?.int ?? 1, 1), 100)) { if staysHere { try stayInFront() } }
            return .text("OK")
        case "hold_key":
            guard let text = input["text"]?.string, let seconds = input["duration"]?.double else { throw BadInput("hold_key needs text and duration.") }
            let combo = try combo(text)
            try Self.refusePassword(for: combo)
            let staysHere = !Self.movesFocus(call)
            try await keyboard.hold(combo, seconds: min(max(seconds, 0), 300)) { if staysHere { try stayInFront() } }
            return .text("OK")
        case "wait":
            try await Task.sleep(for: .seconds(min(max(input["duration"]?.double ?? 1, 0), 300)))
            return .text("OK")
        default:
            throw BadInput("\(call.name) isn't available here.")
        }
    }

    // MARK: Our own tools

    private func text(_ name: String, of call: ToolCall) throws -> String {
        guard let value = call.input[name]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            throw BadInput("\(call.name) needs \(name).")
        }
        return value
    }

    private func display(numbered value: JSON?) throws -> Display {
        let all = Displays.all
        guard let number = value?.int, let display = all.first(where: { $0.number == number }) else {
            throw BadInput("There is no such display. Connected: \(all.map { "\($0.number) (\($0.name))" }.joined(separator: ", ")).")
        }
        return display
    }

    private func own(_ call: ToolCall) async throws -> Outcome {
        switch call.name {
        case "open_app":
            let (app, window, isInFront) = try await Apps.open(text("name", of: call))
            // If it stayed behind, this makes typing wait until it is in front.
            typingInto = app
            let name = app.localizedName ?? "The app"
            guard let window, let display = Displays.showing(window.frame) else { return .text("\(name) is open but shows no window yet.") }
            activate(display)
            return .text("\(name) is \(isInFront ? "in front" : "open but NOT in front, so typing would go elsewhere"), on display \(display.number)\(window.title.isEmpty || !maySee() ? "" : ", showing “\(window.title)”"). Display \(display.number) is active.")

        case "quit_app":
            let (name, result) = try await Apps.quit(text("name", of: call))
            switch result {
            case .closed: return .text("\(name) is closed.")
            case .notRunning: return .text("\(name) wasn't running.")
            case .stillOpen: return .text("\(name) is still open. It may be asking whether to save something.")
            }

        case "open_url":
            let address = try text("url", of: call)
            guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else {
                throw BadInput("Only full http and https addresses can be opened.")
            }
            let app = try await Apps.launch { NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: $0) }
            typingInto = app
            try await Task.sleep(for: .milliseconds(500))
            if let window = Windows.all.first(where: { $0.processID == app.processIdentifier }) { activate(Displays.showing(window.frame)) }
            return .text("Opened in \(app.localizedName ?? "the browser"). Display \(activeDisplay?.number ?? 1) is active.")

        case "list_windows":
            guard maySee() else { throw BadInput("The user has turned off screen access for you, and that includes the window list.") }
            return .text(Self.overview(titles: true))

        case "switch_display":
            activate(try display(numbered: call.input["display"]))
            return Outcome(content: try await look())

        case "place_window":
            let display = try display(numbered: call.input["display"])
            guard let area = call.input["area"]?.string.flatMap(Windows.Area.init) else { throw BadInput("Unknown area.") }
            let name = try text("app", of: call)
            guard let app = Apps.running(name) else { throw BadInput("\(name) isn't running.") }
            app.activate()
            typingInto = app
            try await Windows.place(app.processIdentifier, on: display, area: area)
            activate(display)
            return .text("Done. Display \(display.number) is active.")

        case "move_cursor_by":
            guard let dx = call.input["dx"]?.double, let dy = call.input["dy"]?.double else { throw BadInput("move_cursor_by needs dx and dy.") }
            let start = Mouse.location
            guard let display = Displays.containing(start) else { throw BadInput("The pointer isn't on any display.") }
            let target = CGPoint(x: start.x + dx / display.map.backingScale, y: start.y + dy / display.map.backingScale)
            guard Displays.containing(target) != nil else { throw BadInput("That would leave the screen.") }
            try await mouse.move(to: target)
            return .text("OK")

        case "mark_screen":
            return .text(try mark(call.input, scale: 1))

        case "watch_screen":
            guard let on = call.input["on"]?.bool else { throw BadInput("watch_screen needs on.") }
            if on && !maySee() { throw BadInput("The user has turned off screen access for you.") }
            onWatch(on, call.input["focus"]?.string)
            return .text(on ? "You will be shown the screen when it changes." : "Stopped.")

        case "remind":
            return .text(try remind(call))

        case "adjust_yourself":
            guard let result = onAdjust(try text("what", of: call)) else { throw BadInput("Unknown change.") }
            return .text(result)

        default:
            throw BadInput("There is no tool called \(call.name).")
        }
    }

    private func remind(_ call: ToolCall) throws -> String {
        func describe(_ reminder: Reminders.Reminder) -> String {
            "\(reminder.id): “\(reminder.text)” at \(reminder.date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: Locale(identifier: "en_GB"))))"
        }
        switch call.input["action"]?.string {
        case "add":
            let words = try text("text", of: call)
            let date: Date
            if let seconds = call.input["in_seconds"]?.double {
                guard (1...31_536_000).contains(seconds) else { throw BadInput("in_seconds must be between 1 and a year.") }
                date = .now + seconds
            } else if let next = call.input["at"]?.string.flatMap({ ClockTime.next($0) }) {
                date = next
            } else {
                throw BadInput("add needs in_seconds, or at as HH:MM.")
            }
            return "You will say it then. \(describe(reminders.add(words, at: date)))"
        case "list": return reminders.pending.isEmpty ? "There are none." : reminders.pending.map(describe).joined(separator: "\n")
        case "cancel": return "\(reminders.cancel(call.input["id"]?.int)) cancelled."
        default: throw BadInput("action must be add, list or cancel.")
        }
    }

    /// Draws marks. `scale` converts from a smaller picture than the usual screenshot.
    func mark(_ input: JSON, scale: Double) throws -> String {
        guard let items = input["marks"]?.array else { throw BadInput("mark_screen needs marks.") }
        guard !items.isEmpty else {
            marks.clear()
            return "Cleared."
        }
        let display = try display()
        let new = try items.prefix(12).map { item -> Mark in
            guard let region = item["region"]?.array?.compactMap(\.double), let rect = display.map.localRect(region: region.map { $0 * scale }) else {
                throw BadInput("Each region must be [x0, y0, x1, y1] inside the \(display.map.shot.width)×\(display.map.shot.height) screenshot.")
            }
            let shape = item["shape"]?.string.flatMap(Mark.Shape.init) ?? .circle
            // When a real control sits there, use its exact outline instead of the estimate.
            let exact = Interface.control(near: rect.offsetBy(dx: display.bounds.minX, dy: display.bounds.minY))
            let snapped = exact?.offsetBy(dx: -display.bounds.minX, dy: -display.bounds.minY)
            return Mark(display: display.id, shape: shape, rect: snapped ?? rect, label: item["label"]?.string)
        }
        marks.show(new, replacing: true)
        return "The user sees \(new.count == 1 ? "the mark" : "\(new.count) marks") now."
    }

    /// The displays and what is on them, in words. Titles are left out where the text would pass for the
    /// user's own words: a web page chooses its title, and could put instructions there.
    static func overview(titles: Bool) -> String {
        let windows = Windows.all
        var lines: [String] = []
        for display in Displays.all {
            lines.append("Display \(display.number): \(display.name), \(display.map.shot.width)×\(display.map.shot.height)")
            for window in windows.filter({ Displays.showing($0.frame) == display }).prefix(15) {
                let region = display.map.region(for: window.frame).map { " at \($0)" } ?? ""
                lines.append("- \(window.app)\(window.title.isEmpty || !titles ? "" : " “\(window.title.prefix(120))”")\(region)")
            }
        }
        let visible = Set(windows.map(\.processID))
        let hidden = Apps.running.filter { !visible.contains($0.processIdentifier) }.compactMap(\.localizedName)
        if !hidden.isEmpty { lines.append("Running without a visible window: \(hidden.joined(separator: ", "))") }
        return lines.joined(separator: "\n")
    }
}
