import Foundation
import Testing

@testable import JarvisCore

/// Answers from a script and keeps every request, so tests can check what the API would have seen.
private final class ScriptedServer: Transport, @unchecked Sendable {
    enum Answer {
        case reply([JSON], stop: String)
        case error(Int, String, code: String?)
        case dropAfter(String)
        case hangAfter(String)
    }

    private let lock = NSLock()
    private var answers: [Answer]
    private var received: [(body: JSON, betas: Set<String>)] = []

    init(_ answers: [Answer]) { self.answers = answers }

    var requests: [(body: JSON, betas: Set<String>)] { lock.withLock { received } }

    func open(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, any Error>) {
        let body = try JSON(parsing: request.httpBody ?? Data())
        let betas = Set((request.value(forHTTPHeaderField: "anthropic-beta") ?? "").split(separator: ",").map(String.init))
        let (answer, number) = lock.withLock { received.append((body, betas)); return (answers.removeFirst(), received.count) }
        var events: [JSON] = []
        var failure: (any Error)?
        var ends = true
        var status = 200
        switch answer {
        case .reply(let blocks, let stop):
            events.append(["type": "message_start", "message": ["id": .string("msg_\(number)"), "usage": ["input_tokens": 10, "cache_read_input_tokens": 90, "output_tokens": 1]]])
            for (index, block) in blocks.enumerated() { events += Self.stream(block, at: index) }
            events.append(["type": "message_delta", "delta": ["stop_reason": .string(stop)], "usage": ["output_tokens": 25]])
            events.append(["type": "message_stop"])
        case .error(let code, let message, let detail):
            status = code
            var error: JSON = ["type": "invalid_request_error", "message": .string(message)]
            if let detail { error["details"] = ["error_code": .string(detail)] }
            events = [["type": "error", "error": error]]
        case .dropAfter(let text), .hangAfter(let text):
            events = [["type": "message_start", "message": ["id": "msg_x", "usage": ["input_tokens": 7]]]] + Self.stream(["type": "text", "text": .string(text)], at: 0).dropLast()
            if case .hangAfter = answer { ends = false } else { failure = URLError(.networkConnectionLost) }
        }
        let lines = events.flatMap { status == 200 ? ["event: \($0["type"]!.string!)", "data: \($0.text)"] : [$0.text] }
        let (finishes, ending) = (ends, failure)
        return (status, [:], AsyncThrowingStream { continuation in
            lines.forEach { continuation.yield($0) }
            if finishes { continuation.finish(throwing: ending) }
        })
    }

    private static func stream(_ block: JSON, at index: Int) -> [JSON] {
        var start = block
        var deltas: [JSON] = []
        for (field, delta, name) in [("text", "text_delta", "text"), ("thinking", "thinking_delta", "thinking")] {
            guard let text = block[field]?.string else { continue }
            start[field] = ""
            let middle = text.index(text.startIndex, offsetBy: text.count / 2)
            for half in [text[..<middle], text[middle...]] { deltas.append(["type": .string(delta), .init(name): .string(String(half))]) }
        }
        if let signature = block["signature"] { start["signature"] = ""; deltas.append(["type": "signature_delta", "signature": signature]) }
        if let input = block["input"] { start["input"] = [:]; deltas.append(["type": "input_json_delta", "partial_json": .string(input.text)]) }
        return [["type": "content_block_start", "index": .init(index), "content_block": start]]
            + deltas.map { ["type": "content_block_delta", "index": .init(index), "delta": $0] }
            + [["type": "content_block_stop", "index": .init(index)]]
    }
}

private actor Heard {
    var text = ""
    var abandoned: [Usage] = []
    func add(_ event: StreamEvent) {
        switch event {
        case .text(let piece): text += piece
        case .abandoned(let usage): abandoned.append(usage)
        case .textEnd: break
        }
    }
}

@Suite struct ConversationTests {
    private let setup = Conversation.Setup(model: .opus, effort: .low, system: "sistem", tools: [["type": "computer_toolset_20260801"]])
    private let click: JSON = ["type": "tool_use", "id": "t1", "name": "left_click", "toolset_name": "computer", "input": ["coordinate": [512, 40], "text": "cmd"]]
    private let hidden: JSON = ["type": "thinking", "thinking": "", "signature": "imza=="]
    private func say(_ text: String) -> JSON { ["type": "text", "text": .string(text)] }

    private func client(_ server: ScriptedServer) -> ClaudeClient { ClaudeClient(apiKey: "k", transport: server) }

    @Test func rebuildsTheReplyExactly() async throws {
        let blocks = [hidden, say("Açıyorum."), click]
        let server = ScriptedServer([.reply(blocks, stop: "tool_use")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("Safari'yi aç")])
        let heard = Heard()
        let reply = try await client(server).advance(&conversation) { await heard.add($0) }
        #expect(reply.content == blocks)
        #expect(reply.toolCalls == [ToolCall(id: "t1", toolset: "computer", name: "left_click", input: ["coordinate": [512, 40], "text": "cmd"])])
        #expect(reply.usage == Usage(input: 10, output: 25, cacheRead: 90))
        #expect(await heard.text == "Açıyorum.")
        #expect(conversation.history.last == ["role": "assistant", "content": .array(blocks)])
    }

    @Test func aThreadSendsOnlyWhatIsNew() async throws {
        let server = ScriptedServer([.reply([hidden, click], stop: "tool_use"), .reply([say("Oldu.")], stop: "end_turn")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("tıkla")])
        _ = try await client(server).advance(&conversation) { _ in }
        conversation.add(user: [["type": "tool_result", "tool_use_id": "t1", "toolset_name": "computer", "content": "OK"]])
        _ = try await client(server).advance(&conversation) { _ in }

        let (first, second) = (server.requests[0], server.requests[1])
        #expect(first.body["thread"] == ["type": "create"])
        #expect(first.body["system"] != nil && first.body["tools"] != nil)
        #expect(second.body["thread"] == ["type": "continue", "previous_message_id": "msg_1"])
        #expect(second.body["system"] == nil && second.body["tools"] == nil)
        #expect(second.body["messages"]?.array?.count == 1)
        // A thread refuses requests whose fixed fields differ from its first one.
        for field in ["model", "thinking", "output_config", "cache_control", "fallbacks"] { #expect(first.body[field] == second.body[field]) }
        #expect(first.betas == second.betas && first.betas.contains("message-threads-2026-08-12"))
    }

    @Test func replaysTheUnchangedHistoryWhenTheThreadIsGone() async throws {
        let server = ScriptedServer([
            .reply([hidden, say("Merhaba.")], stop: "end_turn"),
            .error(404, "gone", code: "thread_not_found"),
            .reply([say("Buradayım.")], stop: "end_turn"),
            .reply([say("Evet.")], stop: "end_turn"),
        ])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("selam")])
        _ = try await client(server).advance(&conversation) { _ in }
        conversation.add(user: [say("orada mısın")])
        _ = try await client(server).advance(&conversation) { _ in }
        conversation.add(user: [say("emin misin")])
        _ = try await client(server).advance(&conversation) { _ in }

        let replay = server.requests[2].body
        #expect(replay["thread"] == ["type": "create"])
        #expect(replay["messages"]?.array?.count == 3)
        #expect(replay["messages"]?.array?[0] == server.requests[0].body["messages"]?.array?[0])
        #expect(replay["messages"]?.array?[1] == ["role": "assistant", "content": [hidden, say("Merhaba.")]])
        #expect(server.requests[3].body["thread"] == ["type": "continue", "previous_message_id": "msg_3"])
    }

    @Test func worksWithoutThreadsWhenTheApiRefusesThem() async throws {
        let server = ScriptedServer([
            .error(400, "no threads", code: "thread_unsupported_request"),
            .reply([say("Tamam.")], stop: "end_turn"), .reply([say("Evet.")], stop: "end_turn"),
        ])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("bir")])
        _ = try await client(server).advance(&conversation) { _ in }
        conversation.add(user: [say("iki")])
        _ = try await client(server).advance(&conversation) { _ in }
        #expect(server.requests[1].body["thread"] == nil && server.requests[2].body["thread"] == nil)
        #expect(!server.requests[2].betas.contains("message-threads-2026-08-12"))
        #expect(server.requests[2].body["messages"]?.array?.count == 3)
    }

    @Test func worksWithoutExtrasWhenTheApiRefusesOne() async throws {
        let server = ScriptedServer([
            .error(400, "thinking.display: unknown value", code: nil), .error(400, "thinking.display: unknown value", code: nil),
            .reply([say("Tamam.")], stop: "end_turn"),
        ])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("bir")])
        _ = try await client(server).advance(&conversation) { _ in }
        #expect(server.requests[1].body["thread"] == nil && server.requests[1].body["fallbacks"] != nil)
        #expect(server.requests[2].body["fallbacks"] == nil && server.requests[2].body["thinking"] == ["type": "adaptive"])
        // The thread was only under suspicion for a moment.
        #expect(server.requests[2].betas == ["message-threads-2026-08-12"])

        // A request that is wrong in itself is not sent over and over.
        let wrong = ScriptedServer([.error(400, "messages: invalid", code: nil), .error(400, "messages: invalid", code: nil)])
        conversation.add(user: [say("iki")])
        await #expect(throws: APIError.self) { try await client(wrong).advance(&conversation) { _ in } }
    }

    @Test func retriesOverloadButNotABadKey() async throws {
        let busy = ScriptedServer([.error(529, "busy", code: nil), .reply([say("Geldim.")], stop: "end_turn")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("selam")])
        _ = try await client(busy).advance(&conversation) { _ in }
        #expect(busy.requests.count == 2 && busy.requests[0].body == busy.requests[1].body)

        let broke = ScriptedServer([.error(400, "Your credit balance is too low to access the Anthropic API.", code: nil)])
        conversation.add(user: [say("selam")])
        await #expect(throws: APIError.self) { try await client(broke).advance(&conversation) { _ in } }
        #expect(broke.requests.count == 1)

        let locked = ScriptedServer([.error(401, "invalid x-api-key", code: nil)])
        conversation.add(user: [say("selam")])
        await #expect(throws: APIError.self) { try await client(locked).advance(&conversation) { _ in } }
        #expect(locked.requests.count == 1)
    }

    @Test func neverSaysTheSameThingTwice() async throws {
        let server = ScriptedServer([.dropAfter("Dosyayı buldum")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("bul")])
        let before = conversation.pending
        let heard = Heard()
        await #expect(throws: URLError.self) { try await client(server).advance(&conversation) { await heard.add($0) } }
        #expect(server.requests.count == 1)
        #expect(await heard.abandoned == [Usage(input: 7, output: 4)])
        #expect(conversation.history.isEmpty && conversation.pending == before)
    }

    @Test func countsWhatAnInterruptedReplyHasCost() async throws {
        let api = client(ScriptedServer([.hangAfter("Bir varmış")]))
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("masal anlat")])
        let heard = Heard()
        let reply = Task { [conversation] in
            var working = conversation
            return try await api.advance(&working) { await heard.add($0) }
        }
        while await heard.text != "Bir varmış" { try await Task.sleep(for: .milliseconds(5)) }
        reply.cancel()
        await #expect(throws: CancellationError.self) { try await reply.value }
        #expect(await heard.abandoned == [Usage(input: 7, output: 3)])
    }

    @Test func aModelThatTakesOverMidwayDoesNotRepeatTheClicks() async throws {
        let typing: JSON = ["type": "tool_use", "id": "toolu_9", "name": "type", "toolset_name": "computer", "input": ["text": "selam"]]
        let handover: JSON = ["type": "fallback", "from": ["model": "claude-opus-5-6"], "to": ["model": "claude-opus-4-8"]]
        let server = ScriptedServer([.reply([hidden, say("Açıyorum."), click, handover, say("Yazıyorum."), typing], stop: "tool_use")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("yaz")])
        let reply = try await client(server).advance(&conversation) { _ in }
        #expect(reply.toolCalls.map(\.name) == ["type"])
        #expect(conversation.history.last?["content"] == [say("Açıyorum."), handover, say("Yazıyorum."), typing])
        #expect(conversation.delivery == .createThread)
    }

    @Test func aPauseDoesNotSpoilTheThread() async throws {
        let server = ScriptedServer([.reply([say("Merhaba.")], stop: "end_turn")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("selam")])
        let reply = try await client(server).advance(&conversation) { _ in }
        #expect(conversation.delivery == .continueThread("msg_1"))
        conversation.commit(reply, sentAs: .createThread, at: .now - 290)
        #expect(conversation.delivery == .createThread)
        // A wrong guess about threads doesn't outlive the conversation.
        _ = conversation.recover(from: APIError(status: 400, type: "", message: "", code: "thread_unsupported_request"), sentAs: .createThread)
        #expect(conversation.delivery == .plain)
        conversation.restart(summary: [say("özet")])
        #expect(conversation.delivery == .createThread)
    }

    @Test func followsTheApiOnRetrying() {
        func error(_ status: Int, _ headers: [String: String] = [:], code: String? = nil) -> APIError {
            APIError(status: status, body: code.map { ["error": ["type": "rate_limit_error", "message": "", "details": ["error_code": .string($0)]]] }, headers: headers)
        }
        #expect(error(529).isRetryable && error(429, ["retry-after": "3"]).isRetryable && !error(400).isRetryable)
        #expect(!error(500, ["x-should-retry": "false"]).isRetryable && error(400, ["x-should-retry": "true"]).isRetryable)
        #expect(!error(429, ["retry-after": "300"]).isRetryable && !error(429, code: "enforced_spend_limit_reached").isRetryable)
        #expect(!error(402).isRetryable && error(402).isOutOfCredit)
    }

    @Test func splitsLinesOnlyAtLineFeeds() async throws {
        let bytes = AsyncStream<UInt8> { stream in
            "data: bir\u{2028}iki\u{85}üç\r\n\ndata: son".utf8.forEach { stream.yield($0) }
            stream.finish()
        }
        var lines: [String] = []
        try await URLSessionTransport.eachLine(of: bytes) { lines.append($0) }
        #expect(lines == ["data: bir\u{2028}iki\u{85}üç", "", "data: son"])
    }

    @Test func aRefusalLeavesTheHistoryAlone() async throws {
        let server = ScriptedServer([.reply([click], stop: "refusal")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("...")])
        let heard = Heard()
        await #expect(throws: ClaudeClient.Refused.self) { try await client(server).advance(&conversation) { await heard.add($0) } }
        #expect(conversation.history.isEmpty)
        #expect(await heard.abandoned == [Usage(input: 10, output: 25, cacheRead: 90)])
    }

    @Test func ignoresBlocksWithAnImpossiblePosition() throws {
        var assembler = MessageAssembler()
        for index in [-1, 9_999_999_999] {
            _ = try assembler.consume(["type": "content_block_start", "index": .init(index), "content_block": say("x")])
            _ = try assembler.consume(["type": "content_block_delta", "index": .init(index), "delta": ["type": "text_delta", "text": "x"]])
        }
        #expect(assembler.reply.content.isEmpty)
    }

    @Test func restartingCarriesOnlyTheSummary() async throws {
        let server = ScriptedServer([.reply([hidden, say("Bir.")], stop: "end_turn"), .reply([say("İki.")], stop: "end_turn")])
        var conversation = Conversation(setup: setup)
        conversation.add(user: [say("uzun"), ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": "QUJD"]]])
        #expect(conversation.imageCount == 1 && conversation.imageBytes == 4)
        _ = try await client(server).advance(&conversation) { _ in }
        conversation.restart(summary: [say("özet")])
        _ = try await client(server).advance(&conversation) { _ in }
        #expect(server.requests[1].body["messages"] == [["role": "user", "content": [say("özet")]]])
        #expect(server.requests[1].body["thread"] == ["type": "create"])
        #expect(conversation.imageCount == 0)
    }

    @Test func withdrawsOnlyWhatWasNotAnswered() {
        let picture: JSON = ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": "QUJD"]]
        var conversation = Conversation(setup: setup)
        conversation.restart(summary: [say("özet")])
        conversation.add(user: [["type": "tool_result", "tool_use_id": "t1", "content": [picture]]])
        conversation.add(user: [say("Ahmet'e geliyorum yaz"), picture], isRequest: true)
        #expect(conversation.imageCount == 2)
        let answers = [conversation.withdraw(), conversation.withdraw()]
        #expect(answers == [true, false])
        #expect(conversation.pending.count == 2 && conversation.imageCount == 1 && conversation.imageBytes == 4)
    }

    @Test func sendsHaikuOnlyWhatItAccepts() {
        var haiku = setup
        haiku.model = .haiku
        let conversation = Conversation(setup: haiku)
        #expect(conversation.body(.plain)["thinking"] == ["type": "adaptive"])
        #expect(conversation.body(.plain)["fallbacks"] == nil)
        #expect(conversation.betas(.plain).isEmpty)
    }

    @Test func pricesAReply() {
        let usage = Usage(input: 1000, output: 500, cacheRead: 100_000, cacheWrite: 2000)
        #expect(abs(usage.cost(on: .opus) - (0.004 + 0.01 + 0.02 + 0.01)) < 1e-9)
        #expect(abs(usage.cost(on: .haiku) - 5 * (0.0001 + 0.00025 + 0.001 + 0.00025)) < 1e-9)
        // Two models worked on it; the totals only describe the second.
        var shared = Usage()
        shared.merge(["input_tokens": 1000, "output_tokens": 100, "iterations": [
            ["type": "message", "model": "claude-opus-5-6", "input_tokens": 1000, "output_tokens": 50],
            ["type": "fallback_message", "model": "claude-opus-4-8", "input_tokens": 1000, "output_tokens": 100],
        ]])
        #expect(abs(shared.cost(on: .opus) - (0.004 + 0.001 + 0.005 + 0.0025)) < 1e-9)
    }
}
