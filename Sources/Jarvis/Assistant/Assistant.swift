import AppKit
import AVFoundation
import Carbon.HIToolbox
import JarvisCore
import Observation

/// Listens, thinks, speaks and acts. Everything the interface shows comes from here.
@Observable final class Assistant {
    enum Phase: Equatable { case asleep, listening, thinking, speaking, acting }

    struct Problem: Equatable {
        let text: String
        var needsSettings = false
        /// What is said out loud, when that differs from what is shown.
        var spoken: String?
    }

    let preferences: Preferences
    let spending = Spending()
    let marks = MarkBoard()

    private(set) var journal = Journal()
    private(set) var problem: Problem?
    /// The sentence being spoken.
    private(set) var sentence: String?
    /// What the user is saying, once it is clear that they are talking to us.
    private(set) var hearing: String?
    /// What is being done with the Mac.
    private(set) var action: String?
    private(set) var isThinking = false
    private(set) var isInControl = false
    /// Waiting for a request, so the name isn't needed.
    private(set) var isConversing = false
    private(set) var isMicrophoneOn = false
    private(set) var isWatching = false
    private(set) var level: Float = 0

    @ObservationIgnored let hands: Hands
    @ObservationIgnored private let speaker = Speaker()
    @ObservationIgnored private let watcher = Watcher()
    @ObservationIgnored private let userInput = UserInput()
    @ObservationIgnored private let talkKey = HotKey.talk()
    @ObservationIgnored private let escapeKey = HotKey.escape()
    @ObservationIgnored private var watchesForSecrets: Task<Void, Never>?
    @ObservationIgnored private var ear: Ear?
    @ObservationIgnored private var listening: Task<Void, Never>?
    /// Goes up when the microphone is switched. A sentence that is still being recognised then no longer counts.
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var isHeld = false
    /// We went quiet because the user started talking, and are waiting for the rest of it.
    @ObservationIgnored private var isInterrupting = false
    /// A "dur" without the name, which may still turn out to be the beginning of "Durakta bekliyorum".
    @ObservationIgnored private var doubt: (text: String, wait: Task<Void, Never>)?
    @ObservationIgnored private var stoppedAt: ContinuousClock.Instant?
    /// The user asked for something that would cut off the sentence confirming it.
    private enum LastWish { case microphoneOff, quit }
    @ObservationIgnored private var lastWish: LastWish?
    /// Tells the interface when the mouse and keyboard are about to be used, and when that is over.
    @ObservationIgnored var onControl: (Bool) -> Void = { _ in }

    @ObservationIgnored private var conversation: Conversation
    @ObservationIgnored private var turn: Task<Void, Never>?
    @ObservationIgnored private var acting: Task<[JSON], Never>?
    @ObservationIgnored private var chunker = SentenceChunker()
    @ObservationIgnored private var conversingEnds: Task<Void, Never>?
    /// The user has taken the mouse back; no more control until they ask again.
    @ObservationIgnored private var userTookOver = false
    /// Sentences the user has heard in this turn.
    @ObservationIgnored private var heardThisTurn: [String] = []
    /// Things the model should know at its next turn although they weren't part of the conversation.
    @ObservationIgnored private var notes: [String] = []
    @ObservationIgnored private var lastView: (display: CGDirectDisplayID, picture: [UInt8])?
    @ObservationIgnored private var hasAnswered = true

    /// How a request reached us. One that was `overheard` came without the name, a click or the key.
    enum Manner { case typed, called, overheard }

    /// Something they have asked for and not got an answer to yet.
    private final class Wish {
        let text: String
        let manner: Manner
        /// Its line in the journal.
        let entry: Int
        /// The model has it and has begun to deal with it.
        var isDelivered = false

        init(_ text: String, _ manner: Manner, entry: Int) {
            self.text = text
            self.manner = manner
            self.entry = entry
        }
    }
    @ObservationIgnored private var wishes: [Wish] = []
    /// When the user broke in on a wish. What they say next may be about it.
    @ObservationIgnored private var brokenOffAt: ContinuousClock.Instant?
    /// Until then, someone who goes on talking without the name is still making their request.
    @ObservationIgnored private var asksUntil = ContinuousClock.now
    /// They have called us and not said yet what they want.
    @ObservationIgnored private var wasCalled = false
    /// Requests overheard in a row. A television never runs out of them.
    @ObservationIgnored private var overheardInARow = 0
    /// What we overheard last wasn't meant for us. So it takes the name to interrupt us, even with headphones on.
    @ObservationIgnored private var hasCompany = false
    /// Whether what has just been said or done is something to answer to without the name.
    @ObservationIgnored private var invitesAnswer = false
    /// The output that passed for headphones until our own words came back through the microphone.
    @ObservationIgnored private var leakyOutput: String?
    /// A voice is being tried out. That isn't part of the conversation.
    @ObservationIgnored private var isPreview = false

    init(preferences: Preferences) {
        self.preferences = preferences
        hands = Hands(marks: marks)
        conversation = Conversation(setup: Self.setup(preferences))
        connect()
    }

    private static func setup(_ preferences: Preferences) -> Conversation.Setup {
        Conversation.Setup(model: preferences.model, effort: preferences.effort, system: Prompt.system, tools: Tools.all)
    }

    var phase: Phase {
        if action != nil && isInControl { return .acting }
        if sentence != nil { return .speaking }
        if isThinking { return isInControl ? .acting : .thinking }
        if hearing != nil || isConversing { return .listening }
        return .asleep
    }

    var isBusy: Bool { isThinking || sentence != nil }

    // MARK: Starting up

    private func connect() {
        hands.maySee = { [preferences] in preferences.seesScreen }
        hands.onWatch = { [weak self] on, focus in self?.watch(on, focus: focus) }
        hands.onAdjust = { [weak self] in self?.adjust($0) }
        hands.reminders.onDue = { [weak self] in await self?.remind($0) }

        speaker.onSentence = { [weak self] text in
            guard let self else { return }
            sentence = text
            if !isPreview {
                heardThisTurn.append(text)
                journal.add(.assistant, text, continues: heardThisTurn.count > 1)
            }
            guardUser()
        }
        speaker.onIdle = { [weak self] wasCutOff in
            guard let self else { return }
            // The microphone has heard us until now. When the user broke in, the rest of their sentence is still to come.
            if !wasCutOff, microphoneHearsUs { Task { [ear] in await ear?.startAfresh() } }
            fallSilent()
        }
        speaker.onLevel = { [weak self] in self?.level = $0 }

        userInput.onInterruption = { [weak self] interruption in
            guard let self else { return }
            switch interruption {
            case .escape: stop()
            case .tookOver: yieldToUser()
            }
        }
        talkKey.onChange = { [weak self] down in self?.hold(down) }
        escapeKey.onChange = { [weak self] down in
            if down, HotKey.ownEscape.map({ $0.duration(to: .now) > .milliseconds(400) }) ?? true { self?.stop() }
        }

        watcher.isBusy = { [weak self] in self.map { $0.isBusy || $0.hearing != nil || $0.isConversing || !$0.preferences.seesScreen } ?? true }
        watcher.interval = { [preferences] in max(preferences.watchInterval, 5) }
        watcher.look = { [weak self] display, focus in await self?.glance(at: display, focus: focus) }
    }

    /// Everything has been said, for now or for this turn.
    private func fallSilent() {
        sentence = nil
        level = 0
        isPreview = false
        // Long enough to find the place and do something there.
        marks.fade(after: 30)
        if !isThinking {
            if invitesAnswer, overheardInARow < 8, preferences.listenMode != .holdToTalk { converse(asked: heardThisTurn.last?.hasSuffix("?") == true) }
            grantLastWish()
        }
        guardUser()
    }

    private func say(_ sentences: [String]) {
        if !sentences.isEmpty { invitesAnswer = true }
        sentences.forEach(speaker.say)
    }

    func start() {
        applyVoice()
        speaker.warmUp()
        talkKey.isOn = true
        hands.reminders.start()
        if preferences.listenMode != .holdToTalk { setMicrophone(on: true) }
        let locks = DistributedNotificationCenter.default() as NotificationCenter, workspace = NSWorkspace.shared.notificationCenter
        for (center, name, absence, isAway) in [
            (locks, Notification.Name("com.apple.screenIsLocked"), Absence.locked, true), (locks, Notification.Name("com.apple.screenIsUnlocked"), .locked, false),
            (workspace, NSWorkspace.sessionDidResignActiveNotification, .otherAccount, true), (workspace, NSWorkspace.sessionDidBecomeActiveNotification, .otherAccount, false),
            (workspace, NSWorkspace.screensDidSleepNotification, .displaysAsleep, true), (workspace, NSWorkspace.screensDidWakeNotification, .displaysAsleep, false),
        ] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.note(absence, isAway) }
            }
        }
    }

    /// Nobody should be able to talk to a locked Mac, or to an account in the background. And while the
    /// microphone is on, macOS never goes to sleep, so it has to be off once the displays are.
    enum Absence { case locked, otherAccount, displaysAsleep }
    @ObservationIgnored private var absences: Set<Absence> = []
    /// What was on before they left.
    @ObservationIgnored private var resumes: (listening: Bool, watching: Bool, focus: String?)?

    private func note(_ absence: Absence, _ isAway: Bool) {
        if isAway { absences.insert(absence) } else { absences.remove(absence) }
        if absences.isEmpty {
            guard let before = resumes else { return }
            resumes = nil
            if before.listening { setMicrophone(on: true) }
            if before.watching { watch(true, focus: before.focus) }
        } else if resumes == nil {
            if absences == [.displaysAsleep], isBusy {
                // Not in the middle of a story or a task.
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    if let self, absences.contains(.displaysAsleep) { note(.displaysAsleep, true) }
                }
                return
            }
            resumes = (listening != nil && !closesAfterKey, isWatching, watcher.focus)
            stop()
            // The key can be let go on the lock screen, where we don't hear of it.
            hold(false)
            setMicrophone(on: false)
            watch(false)
        }
    }

    /// Escape and a hand on the mouse only mean something to us while we are doing something.
    private func guardUser() {
        userInput.isOn = isBusy || isInControl
        watchesForSecrets?.cancel()
        guard userInput.isOn else { return escapeKey.isOn = false }
        watchesForSecrets = Task { [weak self] in
            while !Task.isCancelled {
                // Without the permission, or while a password is being typed, keys are hidden from `userInput`.
                self?.escapeKey.isOn = !AXIsProcessTrusted() || IsSecureEventInputEnabled()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func applyVoice() {
        speaker.voiceID = preferences.voiceID
        speaker.rate = Float(preferences.speechRate)
        speaker.language = preferences.language
        speaker.outputUID = preferences.outputUID
    }

    /// Lets the user hear a voice they are choosing.
    func tryVoice() {
        applyVoice()
        guard !isThinking else { return }
        speaker.stop()
        invitesAnswer = false
        isPreview = true
        speaker.say(preferences.language.hasPrefix("tr") ? "Merhaba, ben Jarvis. Sesim böyle geliyor." : "Hello, I'm Jarvis. This is my voice.")
    }

    // MARK: Hearing

    func setMicrophone(on: Bool, afterLastSentence: Bool = false) {
        // Whoever switches it means it to stay that way after the key is let go.
        closesAfterKey = false
        listening?.cancel()
        listening = nil
        ear = nil
        isMicrophoneOn = false
        hearing = nil
        if !afterLastSentence {
            round += 1
            isInterrupting = false
        }
        guard on else { return }
        let locale = Locale(identifier: preferences.language)
        // Names of apps are what people say most and what the recogniser knows least.
        let vocabulary = Array(Set(Apps.installed.compactMap(\.names.last)).sorted().prefix(90))
        let ear = Ear(locale: locale, endSilence: preferences.endSilence, vocabulary: vocabulary) { [weak self, round] event in
            DispatchQueue.main.async {
                guard let self, round == self.round else { return }
                self.receive(event)
            }
        }
        self.ear = ear
        listening = Task { [weak self, preferences] in
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                self?.report(Problem(text: "Seni duyabilmem için mikrofon izni gerekiyor.", needsSettings: true))
                self?.listening = nil
                return
            }
            while true {
                do {
                    let notice = Problem(text: "Konuşma tanıma dili indiriliyor. Bitince seni duymaya başlayacağım.")
                    try await Ear.prepare(locale) { self?.report(notice) }
                    if self?.problem == notice { self?.problem = nil }
                    break
                } catch {
                    if Task.isCancelled { return }
                    self?.report(Problem(text: error.localizedDescription, needsSettings: true))
                    // This Mac can't do it at all. Anything else, such as a lost connection, may pass.
                    guard !(error is InputError) else {
                        self?.listening = nil
                        return
                    }
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            while !Task.isCancelled {
                let microphone = Microphone()
                var pause = 0.7
                do {
                    let (uid, gain) = (preferences.microphoneUID, preferences.microphoneGain)
                    // Opening a device can take most of a second, and Bluetooth longer.
                    let sound = try await Task.detached { try microphone.start(deviceUID: uid, gain: gain) }.value
                    if Task.isCancelled { return microphone.stop() }
                    self?.isMicrophoneOn = true
                    if let trouble = self?.microphoneTrouble, self?.problem == trouble { self?.problem = nil }
                    self?.greet()
                    // Ends when the microphone is switched off or unplugged; then start over with what is there.
                    await withTaskCancellationHandler { await ear.run(sound) } onCancel: { microphone.stop() }
                } catch {
                    let trouble = Problem(text: error.localizedDescription, needsSettings: true)
                    self?.microphoneTrouble = trouble
                    self?.report(trouble)
                    pause = 6
                }
                microphone.stop()
                if Task.isCancelled { return }
                self?.isMicrophoneOn = false
                try? await Task.sleep(for: .seconds(pause))
            }
        }
    }

    @ObservationIgnored private var microphoneTrouble: Problem?
    /// Sentences in a row that the recogniser couldn't handle at all.
    @ObservationIgnored private var recogniserFailures = 0

    /// Once, when everything is in place for the first time. Otherwise all there is to see is a small grey drop.
    func greet() {
        let store = UserDefaults.standard
        guard !store.bool(forKey: "hasGreeted"), hasKey, isMicrophoneOn, Permission.allCases.allSatisfy(\.isGranted) else { return }
        store.set(true, forKey: "hasGreeted")
        say([preferences.language.hasPrefix("tr") ? "Hazırım. Bana Jarvis diye seslenmen yeter." : "I'm ready. Just call me Jarvis."])
    }

    /// The talk key was pressed or let go. It works with the microphone switched off too, and then turns it
    /// on only for as long as it's held.
    func hold(_ down: Bool) {
        guard down != isHeld else { return }
        isHeld = down
        closing?.cancel()
        if down {
            giveWay()
            // Pressed again before it closed, it is on because of the key, not because the user wants it on.
            if listening == nil {
                setMicrophone(on: true)
                closesAfterKey = true
            }
            hearing = ""
        } else if closesAfterKey {
            closing = Task { [weak self] in
                // Leave time for the last sentence to be recognised.
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled, closesAfterKey else { return }
                setMicrophone(on: false, afterLastSentence: true)
            }
        }
        Task { [ear] in await ear?.hold(down) }
    }
    @ObservationIgnored private var closesAfterKey = false
    @ObservationIgnored private var closing: Task<Void, Never>?

    /// A click on the drop: interrupts, or starts listening without the name.
    func toggleTalking() {
        if isBusy { return stop() }
        if isConversing { return endConversing() }
        if listening == nil { setMicrophone(on: true) }
        closesAfterKey = false
        converse(asked: true, wasCalled: true)
    }

    private var activity: Attention.Activity {
        if isInControl { return .acting }
        if sentence != nil { return .speaking }
        return isThinking ? .thinking : .idle
    }

    /// `since` is when the sentence in question began.
    private func situation(held: Bool, since: ContinuousClock.Instant) -> Attention.Situation {
        let mode = preferences.listenMode
        return Attention.Situation(
            mode: mode, activity: activity,
            isConversing: isConversing || (isThinking && !hasAnswered && .now < asksUntil && mode != .holdToTalk),
            isHeld: held, echoes: microphoneHearsUs || hasCompany, ownWords: speaker.words(since: since),
            hasJustStopped: stoppedAt.map { $0.duration(to: .now) < .seconds(6) } ?? false)
    }

    private var microphoneHearsUs: Bool {
        switch preferences.listensThrough {
        case .headphones: return false
        case .speakers: return true
        case .automatic:
            guard let output = speaker.output else { return true }
            // The same virtual device can be both.
            return output.reachesMicrophone || [preferences.microphoneUID, leakyOutput].contains(output.uid)
        }
    }

    private func receive(_ event: Ear.Event) {
        if case .level(let value) = event {
            if hearing != nil || (isConversing && sentence == nil) { level = value }
            return
        }
        if case .partial(let text, _) = event, text == doubt?.text {} else { settleDoubt() }
        switch event {
        case .level: break
        case .partial(let text, let since):
            var now = situation(held: isHeld, since: since)
            let isNamed = Attention.isCalled(.init(text), in: now)
            if isBusy {
                switch Attention.decide(.init(text), in: now) {
                case .stop where isNamed:
                    stop()
                    // "Jarvis dur, onu değil öbürünü": the rest may still be a request.
                    isInterrupting = true
                case .stop:
                    guard doubt == nil else { break }
                    doubt = (text, Task { [weak self, now] in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard let self, !Task.isCancelled, isBusy else { return }
                        stop()
                        isInterrupting = !now.echoes
                    })
                case .listen, .command:
                    // They are talking to us. Be quiet now, not when they have finished.
                    if isNamed || text.split(separator: " ").count >= 2 {
                        giveWay()
                        isInterrupting = true
                    }
                case .ignore: break
                }
                now = situation(held: isHeld, since: since)
            }
            // Talk that isn't meant for us is never shown, and neither is our own voice.
            let mayBeOurs = now.echoes && !now.ownWords.isEmpty
            let isAnswer = (now.isConversing && sentence == nil) || (preferences.listenMode == .always && !isBusy)
            if isHeld || isNamed || isInterrupting || (isAnswer && !mayBeOurs) {
                hearing = mayBeOurs ? WakeWord.split(text)?.after ?? text : text
            }
        case .nothing:
            hearing = nil
            isInterrupting = false
        case .failed(let reason):
            hearing = nil
            isInterrupting = false
            Log.note("recogniser failed: \(reason)")
            recogniserFailures += 1
            // Starting over also fetches the language again if it has gone.
            if recogniserFailures == 3 {
                let closes = closesAfterKey
                setMicrophone(on: true)
                closesAfterKey = closes
            }
        case .heard(let heard, let held, let since):
            recogniserFailures = 0
            hearing = nil
            var now = situation(held: held, since: since)
            if !now.echoes, !held, heard.text.split(separator: " ").count >= 4, Echo.matches(heard: heard.text, spoken: now.ownWords) {
                Log.note("our own voice came back, so these aren't headphones")
                leakyOutput = speaker.output?.uid
            }
            let wasInterrupted = isInterrupting
            isInterrupting = false
            now.isConversing = now.isConversing || wasInterrupted
            switch Attention.decide(heard, in: now) {
            case .ignore:
                // They broke in but couldn't be understood. Let them try again.
                if wasInterrupted { converse(asked: true) }
            case .stop:
                // With nothing else going on, they mean the watching.
                let onlyWatches = isWatching && !isBusy && !wasInterrupted && !now.hasJustStopped
                stop()
                if onlyWatches {
                    watch(false)
                    heardThisTurn = []
                    say(["Ekranı izlemeyi bıraktım."])
                    notes.append("They told you to stop, so you are no longer watching the screen.")
                }
            case .listen:
                giveWay()
                NSSound(named: "Pop")?.play()
                converse(asked: true, wasCalled: true)
            case .command(let text): ask(text, held || wasCalled || Attention.isCalled(heard, in: now) ? .called : .overheard)
            }
        }
    }

    private func settleDoubt() {
        doubt?.wait.cancel()
        doubt = nil
    }

    /// Keeps listening for a while without needing the name.
    private func converse(asked: Bool, wasCalled: Bool = false) {
        guard listening != nil else { return }
        conversingEnds?.cancel()
        isConversing = true
        if wasCalled { (self.wasCalled, overheardInARow) = (true, 0) }
        conversingEnds = Task { [weak self] in
            try? await Task.sleep(for: .seconds(asked ? 14 : 8))
            // Don't cut off someone in the middle of a sentence.
            while !Task.isCancelled, self?.hearing != nil { try? await Task.sleep(for: .milliseconds(300)) }
            if !Task.isCancelled { self?.endConversing() }
        }
    }

    private func endConversing() {
        conversingEnds?.cancel()
        isConversing = false
        wasCalled = false
        if sentence == nil { level = 0 }
        // With the key as the only way in, a click on the drop opened the microphone just for this.
        if preferences.listenMode == .holdToTalk, listening != nil, !isHeld, !closesAfterKey { setMicrophone(on: false) }
    }

    // MARK: Stopping

    /// Goes quiet and lets go of everything, at once. What they had asked for is off.
    func stop() {
        halt("The user stopped you.")
        marks.fade(after: 1)
        if !wishes.isEmpty { journal.add(.action, "Durduruldu") }
        giveUp("The user stopped you.")
    }

    /// The same, but because they have more to say. That can be about what they had asked for, or about a mark.
    private func giveWay() {
        halt("The user broke in with something to say.")
        if !wishes.isEmpty, brokenOffAt == nil { brokenOffAt = .now }
    }

    private func halt(_ reason: String) {
        if isBusy { stoppedAt = .now }
        settleDoubt()
        invitesAnswer = false
        // Not listening any more is a wish that stands. Quitting can wait until they ask again.
        if lastWish == .quit { lastWish = nil }
        hands.stopReason = reason
        if sentence != nil, !isPreview, let last = heardThisTurn.last {
            notes.append("The user cut you off. The last thing they heard was: “\(last)”")
        }
        turn?.cancel()
        acting?.cancel()
        hands.releaseAll()
        isThinking = false
        speaker.stop()
        chunker = SentenceChunker()
        endControl()
        endConversing()
        problem = nil
        guardUser()
    }

    /// What they had asked for is over without an answer. If it just stayed there, it would come back with
    /// the next request and look like something still to be done.
    private func giveUp(_ reason: String) {
        brokenOffAt = nil
        guard !wishes.isEmpty else { return }
        let asked = wishes.map { "“\($0.text)”" }.joined(separator: ", ")
        wishes = []
        withdraw()
        notes.append("\(reason) What they had asked for is off unless they ask again: \(asked)")
    }

    /// Takes back the request the model hasn't answered, with a screenshot it hasn't seen.
    private func withdraw() { if conversation.withdraw() { lastView = nil } }

    /// The user reached for the mouse: stop using it, but finish the conversation properly.
    private func yieldToUser() {
        guard isInControl, !userTookOver else { return }
        Log.note("user took over")
        userTookOver = true
        hands.stopReason = "The user took over the mouse and keyboard. Leave them alone until they ask again, and tell them in a few words that you've let go."
        acting?.cancel()
        hands.releaseAll()
        endControl()
    }

    private func beginControl() {
        isInControl = true
        onControl(true)
        marks.controlled = hands.activeDisplay?.id
        userInput.isGuarding = true
        guardUser()
    }

    private func endControl() {
        // The model can press the mouse button and forget to let go.
        hands.releaseAll()
        if isInControl { onControl(false) }
        isInControl = false
        action = nil
        marks.controlled = nil
        userInput.isGuarding = false
    }

    // MARK: Asking

    /// A request by voice or keyboard. It interrupts whatever is going on.
    func ask(_ text: String, _ manner: Manner = .typed) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let brokenOffAt, brokenOffAt.duration(to: .now) > .seconds(20) { giveUp("They broke in and didn't come back to it.") }
        let previous = turn
        halt("The user broke in with something to say.")
        brokenOffAt = nil
        // Going on doesn't buy more time, or a television could keep us from ever answering.
        if wishes.isEmpty { asksUntil = .now + .seconds(manner == .typed ? 0 : 4) }
        overheardInARow = manner == .overheard ? overheardInARow + 1 : 0
        wishes.append(Wish(text, manner, entry: journal.add(.user, text)))
        hasAnswered = false
        isThinking = true
        guardUser()
        turn = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.answer()
        }
    }

    /// For running a single request from the command line.
    func finish() async {
        await turn?.value
        while speaker.isSpeaking { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private func client(for model: Model) -> ClaudeClient? {
        guard let key = KeyStore.apiKey(for: model.provider) else { return nil }
        if model.provider != .claude { return ClaudeClient(apiKey: key, baseURL: model.provider.address, transport: chatTransport) }
        #if DEBUG
        // Only together with a key from the environment, so the stored key can't be sent anywhere else. Never in
        // the released app: another program could start it with a server of its own and use its permissions.
        let environment = ProcessInfo.processInfo.environment
        if environment["ANTHROPIC_API_KEY"]?.isEmpty == false, let address = environment["ANTHROPIC_BASE_URL"].flatMap(URL.init(string:)) {
            return ClaudeClient(apiKey: key, baseURL: address, transport: transport)
        }
        #endif
        return ClaudeClient(apiKey: key, transport: transport)
    }
    @ObservationIgnored private let transport = URLSessionTransport()
    @ObservationIgnored private let chatTransport = ChatTransport()

    var hasKey: Bool { KeyStore.apiKey(for: preferences.model.provider) != nil }

    /// The model for watching, or the main one when that is free anyway or there is no key for the other.
    private var watchModel: Model {
        preferences.model.isFree || KeyStore.apiKey(for: preferences.watchModel.provider) == nil ? preferences.model : preferences.watchModel
    }

    private func isTooExpensive(_ model: Model) -> Bool { !model.isFree && spending.isOver(preferences.spendingLimit) }

    private func answer() async {
        isThinking = true
        problem = nil
        userTookOver = false
        heardThisTurn = []
        invitesAnswer = false
        chunker = SentenceChunker()
        defer {
            if !Task.isCancelled {
                isThinking = false
                endControl()
                if !speaker.isSpeaking { fallSilent() }
                guardUser()
            }
        }
        guard let client = client(for: preferences.model) else {
            return fail(Problem(text: "Konuşabilmem için \(preferences.model.provider.name) API anahtarı gerekiyor.", needsSettings: true))
        }
        do {
            hands.activate(Displays.focused)
            renewConversation()
            // The first part of a request that they are still making goes along with the rest.
            withdraw()
            let (asked, told) = (wishes, notes.count)
            let message = await compose(asked)
            try Task.checkCancellation()
            conversation.add(user: message, isRequest: true)
            for step in 1... {
                try Task.checkCancellation()
                if isTooExpensive(preferences.model) {
                    return fail(Problem(text: "Bugünkü harcama sınırına ulaştık. Devam etmek istersen sınırı ayarlardan yükselt.", needsSettings: true))
                }
                guard step <= 80 else {
                    wishes = []
                    notes.append("After 80 steps you paused and asked them whether to go on.")
                    return say(["Epey adım attım, burada duruyorum. Devam edeyim mi?"])
                }
                // Not at the first step: that would throw away the request that has just been added.
                if step > 1 { renewConversation(midTask: true) }

                var working = conversation
                let reply = try await client.advance(&working) { [weak self] in await self?.speak($0) }
                conversation = working
                if step == 1 {
                    asked.forEach { $0.isDelivered = true }
                    notes.removeFirst(told)
                }
                spending.add(reply.usage, on: preferences.model)
                Log.note("reply \(reply.stopReason ?? "?") in \(reply.usage.promptTokens) (cached \(reply.usage.cacheRead)) out \(reply.usage.output)")
                say(chunker.flush())

                let calls = reply.toolCalls
                guard !calls.isEmpty else {
                    wishes.removeAll { wish in asked.contains { $0 === wish } }
                    if asked.allSatisfy({ $0.manner == .overheard }) { hasCompany = !invitesAnswer }
                    return
                }
                if reply.stopReason == "tool_use" {
                    conversation.add(user: await operate(calls))
                } else {
                    // Cut off by the length limit: the calls may be incomplete, so none of them is run.
                    conversation.add(user: calls.map { Self.refusal(of: $0, "Not executed: your reply was cut off. Try again in smaller steps.") })
                }
            }
        } catch is CancellationError {
            // Whoever cancelled has already cleaned up.
        } catch {
            // A connection that we closed ourselves also ends up here.
            guard !Task.isCancelled else { return }
            Log.note("request failed: \(error)")
            // Sending the same conversation again would only fail again. Declined content isn't carried over.
            if error is ClaudeClient.Refused {
                conversation = Conversation(setup: Self.setup(preferences))
                lastView = nil
                wishes = []
            } else if let error = error as? APIError, error.status == 400 || error.status == 413 {
                mustRenew = true
            }
            fail(Self.problem(for: error, from: preferences.model.provider))
        }
    }

    private func fail(_ problem: Problem) {
        report(problem, aloud: true)
        giveUp("You couldn't help because something was in the way, and they were told: “\(problem.text)”")
    }

    @ObservationIgnored private var mustRenew = false

    private static func refusal(of call: ToolCall, _ text: String) -> JSON {
        var result: JSON = ["type": "tool_result", "tool_use_id": .string(call.id), "is_error": true, "content": .string(text)]
        if let toolset = call.toolset { result["toolset_name"] = .string(toolset) }
        return result
    }

    private func speak(_ event: StreamEvent) {
        countAbandoned(event, on: preferences.model)
        guard !Task.isCancelled, let turn, !turn.isCancelled else { return }
        switch event {
        case .abandoned: break
        case .text(let piece):
            hasAnswered = true
            say(chunker.add(piece))
        case .textEnd: say(chunker.flush())
        }
    }

    private func countAbandoned(_ event: StreamEvent, on model: Model) {
        if case .abandoned(let usage) = event { spending.add(usage, on: model) }
    }

    private func operate(_ calls: [ToolCall]) async -> [JSON] {
        hasAnswered = true
        // They may have stopped us between the end of the reply and here. What follows runs in a task of its
        // own, which wouldn't notice.
        if Task.isCancelled || (userTookOver && calls.contains(where: Hands.takesControl)) {
            return calls.map { Self.refusal(of: $0, "Not executed. \(hands.stopReason)") }
        }
        invitesAnswer = true
        let task = Task { [hands] in
            await hands.run(calls) { [weak self] in
                if let self, !isInControl { beginControl() }
            } onStart: { [weak self] call in
                guard let self else { return }
                if isInControl { marks.controlled = hands.activeDisplay?.id }
                action = Hands.caption(call)
                journal.add(.action, action ?? call.name)
            }
        }
        acting = task
        let results = await task.value
        acting = nil
        action = nil
        lastView = nil
        return results
    }

    // MARK: What the model gets to know

    private func compose(_ asked: [Wish]) async -> [JSON] {
        // Named in the system prompt.
        let text = asked.filter { !$0.isDelivered }.map { ($0.manner == .overheard ? "[no name] " : "") + $0.text }.joined(separator: "\n")
        let now = Date.now.formatted(Date.FormatStyle(date: .complete, time: .shortened, locale: Locale(identifier: "en_GB")))
        var lines = ["<situation>", now]
        let display = hands.activeDisplay
        if preferences.seesScreen {
            lines.append(Hands.overview(titles: false))
            if let pointer = Displays.containing(Mouse.location), let pixel = pointer.map.pixel(at: Mouse.location) {
                lines.append("Pointer: display \(pointer.number) at (\(pixel.x), \(pixel.y))")
            }
            lines.append("Active: display \(display?.number ?? 1)")
        } else {
            lines.append("The user has turned off screen access for you.")
        }
        lines += notes
        lines.append("</situation>")

        var content: [JSON] = [["type": "text", "text": .string(lines.joined(separator: "\n") + "\n\n" + text)]]
        guard preferences.seesScreen, let display, CGPreflightScreenCaptureAccess() else {
            hands.noteScreen()
            return content
        }
        let picture = try? await ScreenCapture.thumbnail(of: display)
        if let picture, let lastView, lastView.display == display.id, ScreenCapture.difference(lastView.picture, picture) < 0.002 {
            hands.noteScreen()
            content.append(["type": "text", "text": "(The screen looks the same as in the latest screenshot.)"])
        } else if let view = try? await hands.look() {
            content += view
            lastView = picture.map { (display.id, $0) }
        }
        return content
    }

    /// Starts a fresh conversation from a written summary when the settings have changed, when the old one
    /// has grown long, or when it has gone cold: after five minutes neither the cache nor the thread is
    /// left, and every old screenshot would have to be uploaded and paid for again.
    private func renewConversation(midTask: Bool = false) {
        let setup = Self.setup(preferences)
        // Some models charge several times as much for long prompts.
        let limit = min(170_000, (setup.model.longPromptLimit ?? .max) - 8000)
        let isLong = conversation.promptTokens > limit || conversation.imageCount > 70
        let isCold = !midTask && conversation.imageBytes > 1_200_000 && (conversation.lastReplyAt?.timeIntervalSinceNow ?? 0) < -290
        // Old screenshots can go out again with any request. Not after screen access has been switched off.
        let showsTooMuch = !preferences.seesScreen && conversation.imageCount > 0
        guard isLong || isCold || showsTooMuch || (!midTask && (mustRenew || setup != conversation.setup)) else { return }
        mustRenew = false
        Log.note("new conversation (long \(isLong), cold \(isCold), screen off \(showsTooMuch))")
        lastView = nil
        let summary = journal.summary(without: Set(wishes.filter { !$0.isDelivered }.map(\.entry)))
        guard !summary.isEmpty else { return conversation = Conversation(setup: setup) }
        conversation.restart(setup: setup, summary: [["type": "text", "text": .string("""
            <earlier>
            This continues an earlier conversation. What was said and done, oldest first:
            \(summary)
            </earlier>
            """ + (midTask ? "\nYou are in the middle of the last request. \(preferences.seesScreen ? "Take a screenshot and carry on" : "Carry on without seeing the screen")." : ""))]])
    }

    // MARK: Watching

    func watch(_ on: Bool, focus: String? = nil) {
        if on, !preferences.seesScreen {
            return report(Problem(text: "Ekranını görmem kapalı. Ayarlardan açarsan izleyebilirim.", needsSettings: true))
        }
        if on { watcher.start(focus: focus) } else { watcher.stop() }
        isWatching = watcher.isOn
        failedLooks = 0
    }
    @ObservationIgnored private var failedLooks = 0

    /// They count on being told, so it mustn't go blind in silence.
    private func stopWatching(because problem: Problem) {
        watch(false)
        let text = problem.text + " Ekranı izlemeyi bıraktım."
        report(Problem(text: text, needsSettings: problem.needsSettings, spoken: problem.spoken.map { $0 + " Ekranı izlemeyi bıraktım." }), aloud: true)
    }

    private func glance(at display: Display, focus: String?) async {
        let model = watchModel
        guard let client = client(for: model), preferences.seesScreen else { return watch(false) }
        if isTooExpensive(model) { return stopWatching(because: Problem(text: "Bugünkü harcama sınırına ulaştık.", needsSettings: true)) }
        // Smaller than usual: this happens often, and there's nothing to click.
        let size = display.map.shot.fitted(maxEdge: 1400)
        let image: CGImage
        do { image = try await ScreenCapture.shot(of: display, size: size) } catch {
            if !CGPreflightScreenCaptureAccess() { stopWatching(because: Problem(text: "Ekran kaydı iznim yok.", needsSettings: true)) }
            return
        }
        guard !Task.isCancelled, preferences.seesScreen else { return }
        var question = Conversation(
            setup: .init(model: model, effort: .low, system: Prompt.watcher, tools: [Tools.markScreen]), usesThread: false)
        var text = "Said lately, oldest first:\n\(journal.summary(limit: 1500))"
        if let focus { text += "\n\nThey asked you to look out for: \(focus)" }
        if let window = Windows.front { text += "\n\nIn front: \(window.app)" }
        question.add(user: [["type": "text", "text": .string(text)], await ScreenCapture.block(for: image)])
        let reply: Reply
        do {
            reply = try await client.advance(&question) { [weak self] in await self?.countAbandoned($0, on: model) }
            failedLooks = 0
        } catch {
            guard !Task.isCancelled, !(error is ClaudeClient.Refused) else { return }
            // One lost connection isn't worth a word. A bad key, an empty balance or a longer outage is.
            failedLooks += 1
            let isLasting = (error as? APIError).map { !$0.isRetryable } ?? false
            if isLasting || failedLooks >= 3 { stopWatching(because: Self.problem(for: error, from: model.provider)) }
            return
        }
        spending.add(reply.usage, on: model)
        let remark = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        Log.note("glance: \(remark.contains(where: \.isLetter) ? "spoke" : "quiet")")
        // They may have started talking, or stopped the watching, while the model was looking. And after a
        // question of ours, "evet" must not be able to mean two things.
        guard remark.contains(where: \.isLetter), isWatching, !isBusy, !isConversing, hearing == nil else { return }
        hands.activate(display)
        for call in reply.toolCalls where call.name == "mark_screen" {
            _ = try? hands.mark(call.input, scale: Double(display.map.shot.width) / Double(size.width))
        }
        heardThisTurn = []
        chunker = SentenceChunker()
        overheardInARow = 0
        say(chunker.add(remark) + chunker.flush())
        notes.append("While watching the screen you said, unasked: “\(remark)”")
    }

    // MARK: Later, and about itself

    private func remind(_ reminder: Reminders.Reminder) async {
        // Not into the middle of a sentence, theirs or its own, but not a minute late either.
        for _ in 0..<100 where hearing != nil || isBusy { try? await Task.sleep(for: .milliseconds(500)) }
        NSSound(named: "Glass")?.play()
        try? await Task.sleep(for: .milliseconds(800))
        if !isBusy { heardThisTurn = [] }
        overheardInARow = 0
        say([reminder.text])
        notes.append("At \(Date.now.formatted(date: .omitted, time: .shortened)) you reminded them, as they had asked: “\(reminder.text)”")
    }

    /// Changes the user can ask for. Returns what the model should know about it.
    private func adjust(_ what: String) -> String? {
        switch what {
        case "speak_slower", "speak_faster":
            let rate = preferences.speechRate + (what == "speak_slower" ? -0.04 : 0.04)
            guard (0.4...0.65).contains(rate) else { return "That is as \(what == "speak_slower" ? "slow" : "fast") as it goes." }
            preferences.speechRate = rate
            applyVoice()
            return "Done. It applies from your next sentence on."
        case "stop_listening":
            lastWish = .microphoneOff
            return "The microphone goes off once you have finished speaking. Tell them briefly that the menu bar icon switches it back on."
        case "quit":
            lastWish = .quit
            return "Jarvis quits once you have finished speaking. Say goodbye in a word or two."
        default: return nil
        }
    }

    private func grantLastWish() {
        defer { lastWish = nil }
        switch lastWish {
        case .microphoneOff: setMicrophone(on: false)
        case .quit: NSApp.terminate(nil)
        case nil: break
        }
    }

    // MARK: Trouble

    private func report(_ problem: Problem, aloud: Bool = false) {
        self.problem = problem
        guard aloud else { return }
        // A television would only be told the same again.
        invitesAnswer = false
        speaker.say(problem.spoken ?? problem.text)
    }

    func dismissProblem() { problem = nil }

    static func problem(for error: any Error, from provider: Provider) -> Problem {
        switch error {
        case is ClaudeClient.Refused:
            return Problem(text: "Bu isteği yanıtlayamıyorum.")
        case let error as APIError where error.status == 401:
            return Problem(text: "\(provider.name) API anahtarı kabul edilmedi. Ayarlardan kontrol et.", needsSettings: true)
        case let error as APIError where error.isOutOfCredit && provider != .claude:
            return Problem(text: "\(provider.name) hesabının kredisi bitmiş.")
        case let error as APIError where error.isOutOfCredit:
            return Problem(text: "Claude API hesabında kredi yok. platform.claude.com adresinden yükleyince devam ederiz.")
        case let error as APIError where error.isOverSpendLimit:
            return Problem(text: "Claude API hesabının aylık harcama sınırı dolmuş. platform.claude.com adresinden yükseltebilirsin.")
        case let error as APIError where error.status == 403 || error.status == 404:
            return Problem(text: "Anahtarının bu modele izni yok. Ayarlardan başka bir model seç.", needsSettings: true)
        case let error as APIError where error.status == 429:
            return Problem(text: "Çok sık soruyoruz, API biraz beklememizi istiyor.")
        case let error as APIError where error.isRetryable:
            return Problem(text: "\(provider.name) şu an yanıt vermiyor. Birazdan tekrar deneyelim.")
        case let error as APIError:
            return Problem(text: "\(provider.name) isteği geri çevirdi: \(error.message)", spoken: "\(provider.name) isteği geri çevirdi. Ayrıntısı ekranda.")
        case let error as URLError where error.code == .notConnectedToInternet:
            return Problem(text: "İnternet bağlantısı yok.")
        case is URLError:
            return Problem(text: "Bağlantı koptu.")
        default:
            return Problem(text: error.localizedDescription)
        }
    }
}
