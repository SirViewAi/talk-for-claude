import Foundation
import Testing

@testable import JarvisCore

/// Plays an OpenAI-style server and keeps what it was asked.
private final class ChatServer: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(Int, [String])]
    private var received: [(request: URLRequest, body: JSON)] = []

    init(_ answers: [(Int, [String])]) { self.answers = answers }
    var requests: [(request: URLRequest, body: JSON)] { lock.withLock { received } }

    func open(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, any Error>) {
        let body = try JSON(parsing: request.httpBody ?? Data())
        let (status, lines) = lock.withLock { received.append((request, body)); return answers.removeFirst() }
        return (status, [:], AsyncThrowingStream { stream in lines.forEach { stream.yield($0) }; stream.finish() })
    }

    static func chunk(_ delta: JSON, finish: JSON = .null) -> String {
        "data: " + (["id": "chat_1", "choices": [["index": 0, "delta": delta, "finish_reason": finish]]] as JSON).text
    }
    static let end = ["data: " + (["id": "chat_1", "choices": [], "usage": ["prompt_tokens": 120, "completion_tokens": 30, "prompt_tokens_details": ["cached_tokens": 20]]] as JSON).text, "data: [DONE]"]
    static func says(_ text: String) -> (Int, [String]) { (200, [chunk(["role": "assistant", "content": .string(text)], finish: "stop")] + end) }
}

@Suite struct ChatTransportTests {
    private let tools: [JSON] = [["type": "computer_toolset_20260801"], ["name": "open_app", "description": "Open", "input_schema": ["type": "object", "properties": ["name": ["type": "string"]]]]]
    private func say(_ text: String) -> JSON { ["type": "text", "text": .string(text)] }
    private func picture(_ data: String) -> JSON { ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": .string(data)]] }
    private func conversation() -> Conversation { Conversation(setup: .init(model: .nemotron, effort: .low, system: "Sen Jarvis'sin.", tools: tools)) }
    private func client(_ server: ChatServer) -> ClaudeClient { ClaudeClient(apiKey: "nvapi-x", baseURL: Provider.nvidia.address, transport: ChatTransport(over: server)) }

    @Test func translatesAWholeExchange() async throws {
        let server = ChatServer([
            (200, [
                ChatServer.chunk(["role": "assistant", "reasoning_content": "gizli"]), ChatServer.chunk(["content": "Açıyo"]), ChatServer.chunk(["content": "rum."]),
                ChatServer.chunk(["tool_calls": [["index": 0, "id": "c1", "function": ["name": "open_app", "arguments": "{\"name\":"]]]]),
                ChatServer.chunk(["tool_calls": [["index": 0, "function": ["arguments": "\"Safari\"}"]], ["index": 1, "id": "c2", "function": ["name": "left_click", "arguments": "{\"coordinate\":\"[500, 300]\"}"]]]], finish: "tool_calls"),
            ] + ChatServer.end),
            ChatServer.says("Açtım."),
        ])
        var talk = conversation()
        talk.add(user: [say("Safari'yi aç"), picture("QUJD")])
        let reply = try await client(server).advance(&talk) { _ in }
        #expect(reply.text == "Açıyorum." && reply.stopReason == "tool_use")
        let opening: JSON = ["name": "Safari"], clicking: JSON = ["coordinate": [500, 300]]
        let calls = [ToolCall(id: "c1", name: "open_app", input: opening), ToolCall(id: "c2", toolset: "computer", name: "left_click", input: clicking)]
        #expect(reply.toolCalls == calls)
        #expect(reply.usage == Usage(input: 100, output: 30, cacheRead: 20) && reply.usage.cost(on: .nemotron) == 0)

        talk.add(user: [
            ["type": "tool_result", "tool_use_id": "c1", "content": [say("önde")]],
            ["type": "tool_result", "tool_use_id": "c2", "toolset_name": "computer", "is_error": true, "content": [say("olmadı"), picture("REVG")]],
        ])
        _ = try await client(server).advance(&talk) { _ in }

        let (request, first) = server.requests[0]
        #expect(request.url?.absoluteString == "https://integrate.api.nvidia.com/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer nvapi-x" && request.value(forHTTPHeaderField: "x-api-key") == nil)
        #expect(first["tools"]?.array?.count == 18 && first["thread"] == nil && first["thinking"] == nil)
        let instructions: JSON = ["role": "system", "content": "Sen Jarvis'sin."]
        let shown: JSON = ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,QUJD"]]
        #expect(first["messages"]?.array?.first == instructions)
        #expect(first["messages"]?.array?.last?["content"]?.array?.last == shown)
        let second = try #require(server.requests[1].body["messages"]?.array)
        #expect(second.map { $0["role"]?.string } == ["system", "user", "assistant", "tool", "tool", "user"])
        #expect(second[2]["tool_calls"]?.array?.count == 2 && second[4]["content"] == "ERROR: olmadı")
        #expect(second[5]["content"]?.array?.first?["type"] == "image_url")
    }

    @Test func keepsThoughtsToItself() async throws {
        let server = ChatServer([(200, [ChatServer.chunk(["content": "<think>nasıl desem"]), ChatServer.chunk(["content": " acaba</think>\n"]), ChatServer.chunk(["content": "Merhaba."], finish: "stop")] + ChatServer.end)])
        var talk = conversation()
        talk.add(user: [say("selam")])
        let reply = try await client(server).advance(&talk) { _ in }
        #expect(reply.text == "Merhaba." && reply.stopReason == "end_turn")
    }

    @Test func goesOnWithoutPicturesWhenSeeingIsOutOfOrder() async throws {
        let server = ChatServer([(503, ["{\"error\":{\"message\":\"content safety screening is temporarily unavailable\"}}"]), ChatServer.says("Göremiyorum."), ChatServer.says("Hâlâ.")])
        let client = client(server)
        var talk = conversation()
        talk.add(user: [say("ne görüyorsun"), picture("QUJD")])
        #expect(try await client.advance(&talk) { _ in }.text == "Göremiyorum.")
        talk.add(user: [say("ya şimdi"), picture("REVG")])
        _ = try await client.advance(&talk) { _ in }
        #expect(server.requests.count == 3)
        #expect(server.requests.map { $0.body.text.contains("base64") } == [true, false, false])
        #expect(server.requests[1].body.text.contains("out of order"))
    }

    @Test func reportsErrorsInTheUsualWay() async throws {
        let server = ChatServer([(403, ["{\"status\":403,\"title\":\"Forbidden\",\"detail\":\"Authorization failed\"}"]), (404, ["404 page not found"])])
        let api = client(server)
        for (status, message) in [(401, "Authorization failed"), (404, "404 page not found")] {
            var talk = conversation()
            talk.add(user: [say("selam")])
            do {
                _ = try await api.advance(&talk) { _ in }
                Issue.record("no error")
            } catch let error as APIError {
                #expect(error.status == status && error.message == message)
            }
        }
    }

    @Test func aLostConnectionIsNotAnAnswer() async throws {
        var reply = ChatFormat.Reply()
        _ = reply.consume(["id": "x", "choices": [["delta": ["content": "Yarım"]]]])
        #expect(reply.finish().isEmpty)
    }

    @Test func showsOnlyTheLatestScreenshots() {
        let turns = (1...6).map { number -> JSON in ["role": "user", "content": [say("\(number)"), picture("P\(number)")]] }
        let request = ChatFormat.request(from: ["model": "m", "messages": .array(turns)], withPictures: true).text
        #expect((1...6).filter { request.contains("base64,P\($0)") } == [4, 5, 6])
        #expect(ChatFormat.request(from: ["model": "m", "messages": .array(turns)], withPictures: true)["messages"]?.array?.count == 1)
    }
}
