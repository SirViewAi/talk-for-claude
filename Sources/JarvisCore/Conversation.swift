import Foundation

/// The whole exchange with the model, and the rules for sending it.
///
/// Earlier turns are never edited: the API rejects the model's reasoning blocks once anything before
/// them has changed. To shorten a conversation, start a new one (`restart`).
///
/// Requests use a message thread, which keeps the conversation on the server for a few minutes so that
/// each request uploads only the new messages. Without it every step would upload every screenshot
/// again. Threads are best-effort, so the full history stays here and is replayed when one is gone.
public struct Conversation: Sendable {
    public struct Setup: Equatable, Sendable {
        public var model: Model
        public var effort: Effort
        public var system: String
        public var tools: [JSON]

        public init(model: Model, effort: Effort, system: String, tools: [JSON]) {
            self.model = model
            self.effort = effort
            self.system = system
            self.tools = tools
        }
    }

    enum Delivery: Equatable { case continueThread(String), createThread, plain }

    public private(set) var setup: Setup
    /// Turns the API has accepted, ending with the model's latest reply.
    public private(set) var history: [JSON] = []
    private struct Waiting: Sendable {
        let message: JSON
        let isRequest: Bool
    }
    private var waiting: [Waiting] = []
    /// Messages to be sent with the next request.
    public var pending: [JSON] { waiting.map(\.message) }

    private var threadID: String?
    private let wantsThread: Bool
    private var threadsWork: Bool
    /// Threads were switched off to find out whether they were the reason for an error.
    private var isTryingWithoutThread = false
    private var replayedLastTurn = false
    /// Conveniences that a request also works without.
    private var usesExtras = true

    public private(set) var promptTokens = 0
    public private(set) var imageCount = 0
    public private(set) var imageBytes = 0
    public private(set) var lastReplyAt: Date?

    /// A conversation of a single question doesn't gain anything from a thread.
    public init(setup: Setup, usesThread: Bool = true) {
        self.setup = setup
        wantsThread = usesThread && setup.model.provider == .claude
        threadsWork = wantsThread
    }

    // MARK: Adding

    /// `isRequest` marks what can be withdrawn as long as it hasn't been answered.
    public mutating func add(user content: [JSON], isRequest: Bool = false) {
        waiting.append(Waiting(message: ["role": "user", "content": .array(content)], isRequest: isRequest))
        count(content)
    }

    /// Takes back requests that haven't been answered, pictures and all. The results of tool calls stay,
    /// because the model's last reply can't stand without them. Returns whether there were any.
    @discardableResult
    public mutating func withdraw() -> Bool {
        let withdrawn = waiting.filter(\.isRequest)
        waiting.removeAll(where: \.isRequest)
        for request in withdrawn { count(request.message["content"]?.array ?? [], times: -1) }
        return !withdrawn.isEmpty
    }

    private mutating func count(_ blocks: [JSON], times: Int = 1) {
        for block in blocks {
            if let data = block["source"]?["data"]?.string {
                imageCount += times
                imageBytes += times * data.utf8.count
            }
            if let nested = block["content"]?.array { count(nested, times: times) }
        }
    }

    /// Starts over with only `summary` carried across.
    public mutating func restart(setup: Setup? = nil, summary: [JSON]) {
        let usesExtras = usesExtras
        self = Conversation(setup: setup ?? self.setup, usesThread: wantsThread)
        self.usesExtras = usesExtras
        if !summary.isEmpty { add(user: summary) }
    }

    // MARK: Requests

    /// The API keeps a thread for five minutes after its last reply.
    private var threadHasExpired: Bool { (lastReplyAt?.timeIntervalSinceNow ?? 0) < -285 }

    var delivery: Delivery {
        guard threadsWork else { return .plain }
        guard let threadID, !threadHasExpired else { return .createThread }
        return .continueThread(threadID)
    }

    func body(_ delivery: Delivery) -> JSON {
        var body: JSON = [
            "model": .string(setup.model.id),
            "max_tokens": 32000,
            "thinking": setup.model.returnsProgressNotes && usesExtras
                ? ["type": "adaptive", "display": "updates"] : ["type": "adaptive"],
            "output_config": ["effort": .string(setup.effort.rawValue)],
            // Moves forward by itself as the conversation grows, so each turn reads the previous one from cache.
            "cache_control": ["type": "ephemeral"],
        ]
        if setup.model.hasServerFallback && usesExtras { body["fallbacks"] = "default" }
        if case .continueThread(let id) = delivery {
            body["thread"] = ["type": "continue", "previous_message_id": .string(id)]
            body["messages"] = .array(pending)
        } else {
            if delivery == .createThread { body["thread"] = ["type": "create"] }
            body["system"] = [
                ["type": "text", "text": .string(setup.system), "cache_control": ["type": "ephemeral"]]
            ]
            body["tools"] = .array(setup.tools)
            body["messages"] = .array(history + pending)
        }
        return body
    }

    func betas(_ delivery: Delivery) -> [String] {
        var betas: [String] = []
        if setup.model.returnsProgressNotes && usesExtras { betas.append("thinking-display-updates-2026-08-18") }
        if setup.model.hasServerFallback && usesExtras { betas.append("server-side-fallback-2026-07-01") }
        if delivery != .plain { betas.append("message-threads-2026-08-12") }
        return betas
    }

    // MARK: Outcomes

    mutating func commit(_ reply: Reply, sentAs delivery: Delivery, at date: Date = .now) {
        history += pending
        waiting = []
        if !reply.content.isEmpty { history.append(["role": "assistant", "content": .array(reply.content)]) }
        promptTokens = reply.usage.promptTokens + reply.usage.output
        lastReplyAt = date
        isTryingWithoutThread = false
        replayedLastTurn = delivery == .createThread && history.count > 2
        threadID = delivery == .plain || reply.servedByFallback || reply.id.isEmpty ? nil : reply.id
    }

    /// Reacts to an error that only concerns how the request was sent, not what it says. Returns true when
    /// it should be sent again.
    mutating func recover(from error: APIError, sentAs delivery: Delivery) -> Bool {
        guard delivery != .plain else {
            if isTryingWithoutThread {
                // It fails without a thread as well, so that wasn't the reason.
                isTryingWithoutThread = false
                threadsWork = wantsThread
            }
            // Beta features come and go. The assistant should keep working when one is no longer accepted.
            let names = ["fallback", "display", "beta"]
            guard usesExtras, error.status == 400, names.contains(where: error.message.lowercased().contains) else { return false }
            usesExtras = false
            return true
        }
        switch error.code {
        case "thread_not_found", "thread_already_continued", "thread_continue_in_flight", "thread_fingerprint_mismatch":
            if case .continueThread = delivery {
                // Gone again straight after a full replay: the API can't keep this conversation.
                if error.code == "thread_not_found" && replayedLastTurn { threadsWork = false }
                threadID = nil
                return true
            }
            threadsWork = false
            return true
        case "thread_unsupported_request":
            threadsWork = false
            return true
        default:
            // Any other rejection might come from the thread. One try without it settles that. An empty
            // balance can also be a 400, and has nothing to do with how the request was sent.
            guard error.status == 400, !error.isOutOfCredit, !error.isOverSpendLimit else { return false }
            threadsWork = false
            isTryingWithoutThread = true
            return true
        }
    }
}

extension ClaudeClient {
    public struct Refused: Error {}

    /// Sends what is pending in `conversation` and returns the reply, retrying what is worth retrying.
    public func advance(
        _ conversation: inout Conversation,
        onEvent: @Sendable (StreamEvent) async -> Void
    ) async throws -> Reply {
        var failures = 0
        while true {
            let delivery = conversation.delivery
            let spoken = Flag()
            do {
                let reply = try await stream(conversation.body(delivery), betas: conversation.betas(delivery)) { event in
                    if case .text = event { spoken.raise() }
                    await onEvent(event)
                }
                if reply.stopReason == "refusal" {
                    await onEvent(.abandoned(reply.usage))
                    throw Refused()
                }
                conversation.commit(reply, sentAs: delivery)
                return reply
            } catch let error as APIError {
                if conversation.recover(from: error, sentAs: delivery) { continue }
                guard error.isRetryable, failures < 4, !spoken.isRaised else { throw error }
                failures += 1
                try await Self.pause(failures, atLeast: error.retryAfter)
            } catch let error as URLError where error.code != .cancelled {
                // Once part of a reply has been spoken, trying again would say it twice.
                guard failures < 3, !spoken.isRaised, error.code != .notConnectedToInternet else { throw error }
                failures += 1
                try await Self.pause(failures, atLeast: nil)
            }
        }
    }

    private static func pause(_ failures: Int, atLeast seconds: Double?) async throws {
        let backoff = 0.5 * pow(2, Double(failures - 1)) * Double.random(in: 0.8...1.2)
        try await Task.sleep(for: .seconds(min(max(backoff, seconds ?? 0), 30)))
    }
}

/// A one-way switch that can be flipped from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.withLock { raised = true } }
    var isRaised: Bool { lock.withLock { raised } }
}
