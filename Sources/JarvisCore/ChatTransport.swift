import Foundation

/// Lets a model behind an OpenAI-style API stand in for Claude. Requests and replies are translated on the way,
/// so the rest of the app knows only one format.
public final class ChatTransport: Transport, @unchecked Sendable {
    private let web: any Transport
    private let lock = NSLock()
    private var picturesFailedAt: Date?

    public init(over web: any Transport = URLSessionTransport()) { self.web = web }

    public func open(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, any Error>) {
        let body = try JSON(parsing: request.httpBody ?? Data())
        var chat = URLRequest(url: (request.url ?? URL(filePath: "/")).deletingLastPathComponent().appending(path: "chat/completions"))
        chat.httpMethod = "POST"
        chat.setValue("Bearer " + (request.value(forHTTPHeaderField: "x-api-key") ?? ""), forHTTPHeaderField: "authorization")
        chat.setValue("application/json", forHTTPHeaderField: "content-type")

        let hasPictures = ChatFormat.hasPictures(body)
        let showsPictures = lock.withLock { (picturesFailedAt?.timeIntervalSinceNow ?? -.infinity) < -60 }
        chat.httpBody = ChatFormat.request(from: body, withPictures: showsPictures).serialized()
        var answer = try await web.open(chat)
        if hasPictures, showsPictures, answer.status != 200, ![401, 403, 404, 429].contains(answer.status) {
            // Seeing can be out of order while talking still works. Then go on without the picture, and say so.
            chat.httpBody = ChatFormat.request(from: body, withPictures: false).serialized()
            answer = try await web.open(chat)
            if answer.status == 200 { lock.withLock { picturesFailedAt = .now } }
        }
        let (status, headers, lines) = answer
        return (status == 403 ? 401 : status, headers, status == 200 ? Self.translate(lines) : Self.error(status, lines))
    }

    private static func translate(_ lines: AsyncThrowingStream<String, any Error>) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var reply = ChatFormat.Reply()
                    for try await line in lines where line.hasPrefix("data:") {
                        let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if data == "[DONE]" { break }
                        for event in reply.consume(try JSON(parsing: data)) { continuation.yield("data: " + event.text) }
                    }
                    for event in reply.finish() { continuation.yield("data: " + event.text) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Error bodies come in several shapes, some of them plain text.
    private static func error(_ status: Int, _ lines: AsyncThrowingStream<String, any Error>) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            Task {
                var text = ""
                do { for try await line in lines { text += line } } catch {}
                let body = try? JSON(parsing: text)
                let message = body?["error"]?["message"]?.string ?? body?["detail"]?.string ?? body?["error"]?.string ?? body?["message"]?.string ?? String(text.prefix(200))
                let error: JSON = ["type": "error", "error": ["type": .string("http_\(status)"), "message": .string(message)]]
                continuation.yield(error.text)
                continuation.finish()
            }
        }
    }
}

enum ChatFormat {
    /// Earlier screenshots show a screen that is long gone, and each is uploaded and read again every time.
    static let keptPictures = 3
    private static let noPicture: JSON = ["type": "text", "text": "(A picture belongs here, but looking at pictures is out of order right now. Work without it, and tell the user if you need to see.)"]

    static func hasPictures(_ body: JSON) -> Bool { !pictures(in: body["messages"]).isEmpty }

    private static func pictures(in value: JSON?) -> [JSON] {
        switch value {
        case .array(let items): items.flatMap { pictures(in: $0) }
        case .object: value?["type"]?.string == "image" ? [value!] : pictures(in: value?["content"])
        default: []
        }
    }

    // MARK: Asking

    static func request(from body: JSON, withPictures: Bool) -> JSON {
        var messages: [JSON] = []
        let system = (body["system"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
        if !system.isEmpty { messages.append(["role": "system", "content": .string(system)]) }

        var old = pictures(in: body["messages"]).count - keptPictures
        func picture(_ block: JSON) -> JSON {
            old -= 1
            if old >= 0 { return ["type": "text", "text": "(An earlier screenshot.)"] }
            guard withPictures, let data = block["source"]?["data"]?.string, let type = block["source"]?["media_type"]?.string else { return noPicture }
            return ["type": "image_url", "image_url": ["url": .string("data:\(type);base64,\(data)")]]
        }
        for turn in body["messages"]?.array ?? [] {
            let blocks = turn["content"]?.array ?? [["type": "text", "text": turn["content"] ?? ""]]
            if turn["role"]?.string == "assistant" {
                var message: JSON = ["role": "assistant", "content": .string(text(of: blocks))]
                let calls = blocks.filter { $0["type"]?.string == "tool_use" }.map { block -> JSON in
                    ["id": block["id"] ?? "", "type": "function", "function": ["name": block["name"] ?? "", "arguments": .string((block["input"] ?? [:]).text)]]
                }
                if !calls.isEmpty { message["tool_calls"] = .array(calls) }
                messages.append(message)
                continue
            }
            var parts: [JSON] = []
            for block in blocks {
                switch block["type"]?.string {
                case "tool_result":
                    // An answer to a call can only be text here, so its picture follows as if the user had sent it.
                    let content = block["content"]?.array ?? [["type": "text", "text": block["content"] ?? ""]]
                    messages.append([
                        "role": "tool", "tool_call_id": block["tool_use_id"] ?? "",
                        "content": .string((block["is_error"]?.bool == true ? "ERROR: " : "") + text(of: content)),
                    ])
                    parts += content.filter { $0["type"]?.string == "image" }.map(picture)
                case "image": parts.append(picture(block))
                case "text": parts.append(["type": "text", "text": block["text"] ?? ""])
                default: break
                }
            }
            guard !parts.isEmpty else { continue }
            // Many models insist on user and assistant taking turns.
            if messages.last?["role"]?.string == "user", let before = messages.removeLast()["content"] {
                parts = (before.array ?? [["type": "text", "text": before]]) + parts
            }
            let onlyText = parts.allSatisfy { $0["type"]?.string == "text" }
            messages.append(["role": "user", "content": onlyText ? .string(text(of: parts)) : .array(parts)])
        }

        var request: JSON = [
            "model": body["model"] ?? "", "messages": .array(messages), "stream": true, "stream_options": ["include_usage": true],
            "max_tokens": .init(min(body["max_tokens"]?.int ?? 4096, 8192)),
        ]
        let tools = (body["tools"]?.array ?? []).flatMap { tool in
            tool["type"]?.string?.hasPrefix("computer_toolset") == true
                ? computer : [function(tool["name"]?.string ?? "", tool["description"]?.string ?? "", tool["input_schema"] ?? [:])]
        }
        if !tools.isEmpty { request["tools"] = .array(tools) }
        return request
    }

    private static func text(of blocks: [JSON]) -> String {
        blocks.compactMap { $0["type"]?.string == "text" ? $0["text"]?.string : nil }.joined(separator: "\n")
    }

    private static func function(_ name: String, _ description: String, _ schema: JSON) -> JSON {
        ["type": "function", "function": ["name": .string(name), "description": .string(description), "parameters": schema]]
    }

    // MARK: Anthropic's computer actions, spelled out for models that don't know them

    private static let point: JSON = ["type": "array", "items": ["type": "integer"], "description": "[x, y] in pixels of the latest screenshot"]
    private static let held: JSON = ["type": "string", "description": "Modifier keys to hold meanwhile, e.g. shift or cmd"]
    private static let seconds: JSON = ["type": "number", "description": "Seconds"]

    private static let actions: [(name: String, description: String, properties: JSON, required: [String])] = [
        ("screenshot", "Take a new screenshot of the active display.", [:], []),
        ("zoom", "Look closely at a part of the screen.", ["region": ["type": "array", "items": ["type": "integer"], "description": "[x0, y0, x1, y1] in pixels of the latest screenshot"]], ["region"]),
        ("left_click", "Click. Without a coordinate, where the pointer is.", ["coordinate": point, "text": held], []),
        ("right_click", "Click with the right button.", ["coordinate": point, "text": held], []),
        ("middle_click", "Click with the middle button.", ["coordinate": point, "text": held], []),
        ("double_click", "Double-click.", ["coordinate": point, "text": held], []),
        ("triple_click", "Triple-click, which selects a line or paragraph.", ["coordinate": point, "text": held], []),
        ("left_click_drag", "Drag from one place to another.", ["start_coordinate": point, "coordinate": point, "text": held], ["start_coordinate", "coordinate"]),
        ("left_mouse_down", "Press the left button and keep it down.", [:], []),
        ("left_mouse_up", "Let go of the left button.", [:], []),
        ("mouse_move", "Move the pointer.", ["coordinate": point], ["coordinate"]),
        ("cursor_position", "Ask where the pointer is.", [:], []),
        ("scroll", "Scroll.", ["coordinate": point, "scroll_direction": ["type": "string", "enum": ["up", "down", "left", "right"]], "scroll_amount": ["type": "integer", "description": "Wheel clicks"], "text": held], ["scroll_direction", "scroll_amount"]),
        ("type", "Type text where the keyboard focus is.", ["text": ["type": "string"]], ["text"]),
        ("key", "Press a key or a shortcut.", ["text": ["type": "string", "description": "e.g. Return, cmd+c, ctrl+Right, volumeup"], "repeat": ["type": "integer"]], ["text"]),
        ("hold_key", "Hold a key down for a while.", ["text": ["type": "string"], "duration": seconds], ["text", "duration"]),
        ("wait", "Wait.", ["duration": seconds], ["duration"]),
    ]
    private static let computer = actions.map { function($0.name, $0.description, ["type": "object", "properties": $0.properties, "required": .array($0.required.map(JSON.string))]) }
    private static let computerNames = Set(actions.map(\.name))

    /// Fields that hold numbers, lists or switches. Smaller models put them in quotes now and then.
    private static let unquoted: Set<String> = [
        "coordinate", "start_coordinate", "region", "marks", "duration", "scroll_amount", "repeat", "display", "dx", "dy", "in_seconds", "id", "on",
    ]

    private static func input(_ arguments: String) -> JSON {
        guard case .object(let members)? = try? JSON(parsing: arguments) else { return [:] }
        return .object(members.map { member in
            guard unquoted.contains(member.key), let quoted = member.value.string, let value = try? JSON(parsing: quoted) else { return member }
            return JSON.Member(member.key, value)
        })
    }

    // MARK: Answering

    /// Turns the pieces of a streamed answer into the events Claude would have sent.
    struct Reply {
        private var hasStarted = false
        private var index = 0
        private var isTextOpen = false
        private var isThinking = false
        private var calls: [(id: String, name: String, arguments: String)] = []
        private var stopReason: String?
        private var usage: JSON = [:]

        mutating func consume(_ chunk: JSON) -> [JSON] {
            var events: [JSON] = []
            if !hasStarted {
                hasStarted = true
                events.append(["type": "message_start", "message": ["id": chunk["id"] ?? "chat", "usage": ["input_tokens": 0, "output_tokens": 0]]])
            }
            if let used = chunk["usage"], let read = used["prompt_tokens"]?.int {
                let cached = used["prompt_tokens_details"]?["cached_tokens"]?.int ?? 0
                usage = ["input_tokens": .init(max(read - cached, 0)), "cache_read_input_tokens": .init(cached), "output_tokens": used["completion_tokens"] ?? 0]
            }
            guard let choice = chunk["choices"]?.array?.first else { return events }
            if let piece = choice["delta"]?["content"]?.string { events += say(piece) }
            for part in choice["delta"]?["tool_calls"]?.array ?? [] {
                let place = part["index"]?.int ?? calls.count
                guard (0..<64).contains(place) else { continue }
                while calls.count <= place { calls.append(("", "", "")) }
                if let id = part["id"]?.string, !id.isEmpty { calls[place].id = id }
                if let name = part["function"]?["name"]?.string, !name.isEmpty { calls[place].name = name }
                calls[place].arguments += part["function"]?["arguments"]?.string ?? ""
            }
            if let reason = choice["finish_reason"]?.string { stopReason = reason }
            return events
        }

        /// Some models think out loud between `<think>` tags. That isn't for the user's ears.
        private mutating func say(_ piece: String) -> [JSON] {
            var piece = piece
            if let start = piece.range(of: "<think>") {
                isThinking = true
                piece.removeSubrange(start.lowerBound...)
            }
            if isThinking {
                guard let end = piece.range(of: "</think>") else { return [] }
                isThinking = false
                piece = String(piece[end.upperBound...])
            }
            guard !piece.isEmpty, isTextOpen || piece.contains(where: { !$0.isWhitespace }) else { return [] }
            var events: [JSON] = []
            if !isTextOpen {
                isTextOpen = true
                events.append(["type": "content_block_start", "index": .init(index), "content_block": ["type": "text", "text": ""]])
            }
            return events + [["type": "content_block_delta", "index": .init(index), "delta": ["type": "text_delta", "text": .string(piece)]]]
        }

        /// Without a reason for stopping, the connection was lost, and the reply stays unfinished.
        mutating func finish() -> [JSON] {
            guard let stopReason else { return [] }
            var events: [JSON] = []
            if isTextOpen {
                events.append(["type": "content_block_stop", "index": .init(index)])
                index += 1
            }
            for (number, call) in calls.enumerated() where !call.name.isEmpty {
                var block: JSON = ["type": "tool_use", "id": .string(call.id.isEmpty ? "call_\(number)" : call.id), "name": .string(call.name), "input": [:]]
                if computerNames.contains(call.name) { block["toolset_name"] = "computer" }
                events += [
                    ["type": "content_block_start", "index": .init(index), "content_block": block],
                    ["type": "content_block_delta", "index": .init(index), "delta": ["type": "input_json_delta", "partial_json": .string(input(call.arguments).text)]],
                    ["type": "content_block_stop", "index": .init(index)],
                ]
                index += 1
            }
            let reason: JSON = switch stopReason {
            case "length": "max_tokens"
            case "content_filter": "refusal"
            default: calls.isEmpty ? "end_turn" : "tool_use"
            }
            return events + [["type": "message_delta", "delta": ["stop_reason": reason], "usage": usage], ["type": "message_stop"]]
        }
    }
}
