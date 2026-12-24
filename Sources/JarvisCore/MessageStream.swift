import Foundation

/// One tool call from the model.
public struct ToolCall: Equatable, Sendable {
    public let id: String
    /// `"computer"` for the built-in screen, mouse and keyboard actions; nil for our own tools.
    public let toolset: String?
    public let name: String
    public let input: JSON

    public init(id: String, toolset: String? = nil, name: String, input: JSON) {
        self.id = id
        self.toolset = toolset
        self.name = name
        self.input = input
    }
}

/// A finished reply, with its content kept exactly as it has to be sent back.
public struct Reply: Equatable, Sendable {
    public var id = ""
    public var content: [JSON] = []
    public var stopReason: String?
    public var usage = Usage()
    /// Another model answered because the first one declined. The API doesn't keep such a turn in a thread.
    public var servedByFallback = false

    public init() {}

    public var toolCalls: [ToolCall] {
        content.compactMap { block in
            guard block["type"]?.string == "tool_use", let id = block["id"]?.string, let name = block["name"]?.string
            else { return nil }
            return ToolCall(id: id, toolset: block["toolset_name"]?.string, name: name, input: block["input"] ?? [:])
        }
    }

    /// Everything meant for the user. A note written before a tool call comes back as a `thinking` block.
    public var text: String {
        content.compactMap { block in
            switch block["type"]?.string {
            case "text": block["text"]?.string
            case "thinking": block["thinking"]?.string
            default: nil
            }
        }
        .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

public enum StreamEvent: Equatable, Sendable {
    /// A piece of something the user should hear.
    case text(String)
    /// The current piece of speech is complete, even if it doesn't end with a full stop.
    case textEnd
    /// The reply won't be used: it was interrupted, lost or declined. This much of it is paid for all the same.
    case abandoned(Usage)
}

public struct APIError: Error, Equatable, Sendable {
    public var status: Int
    public var type: String
    public var message: String
    /// Machine-readable detail, for example `thread_not_found`.
    public var code: String?
    public var retryAfter: Double?
    /// The API's own word on whether to try again, when it gives one.
    public var shouldRetry: Bool?

    public init(status: Int, type: String, message: String, code: String? = nil, retryAfter: Double? = nil, shouldRetry: Bool? = nil) {
        self.status = status
        self.type = type
        self.message = message
        self.code = code
        self.retryAfter = retryAfter
        self.shouldRetry = shouldRetry
    }

    init(status: Int, body: JSON?, headers: [String: String] = [:]) {
        let error = body?["error"]
        self.init(
            status: status,
            type: error?["type"]?.string ?? "http_\(status)",
            message: error?["message"]?.string ?? "HTTP \(status)",
            code: error?["details"]?["error_code"]?.string,
            retryAfter: headers["retry-after"].flatMap(Double.init),
            shouldRetry: headers["x-should-retry"].flatMap(Bool.init))
    }

    public var isOutOfCredit: Bool { status == 402 || type == "billing_error" || message.localizedCaseInsensitiveContains("credit balance") }
    /// The monthly limit set in the Console or by the account's tier. It stays until someone raises it.
    public var isOverSpendLimit: Bool { code == "enforced_spend_limit_reached" }

    public var isRetryable: Bool {
        // Nobody waits half a minute for an answer without a word.
        guard !isOutOfCredit, !isOverSpendLimit, retryAfter ?? 0 <= 30 else { return false }
        return shouldRetry ?? (status == 408 || status == 409 || status == 429 || status >= 500
            || ["overloaded_error", "api_error", "rate_limit_error", "timeout_error"].contains(type))
    }
}

/// Rebuilds a reply from its server-sent events.
struct MessageAssembler {
    private(set) var reply = Reply()
    private(set) var isComplete = false
    private var partialInput: [Int: String] = [:]

    /// Takes the JSON of one `data:` line and returns what the user should hear because of it.
    mutating func consume(_ event: JSON) throws -> [StreamEvent] {
        switch event["type"]?.string {
        case "message_start":
            reply.id = event["message"]?["id"]?.string ?? ""
            merge(event["message"]?["usage"])

        case "content_block_start":
            guard let index = event["index"]?.int, (0..<10_000).contains(index), let block = event["content_block"] else { break }
            while reply.content.count <= index { reply.content.append(.null) }
            reply.content[index] = block
            if block["type"]?.string == "fallback" { reply.servedByFallback = true }
            if let text = block["text"]?.string, !text.isEmpty { return [.text(text)] }

        case "content_block_delta":
            guard let index = event["index"]?.int, reply.content.indices.contains(index), let delta = event["delta"]
            else { break }
            switch delta["type"]?.string {
            case "text_delta":
                let text = delta["text"]?.string ?? ""
                reply.content[index]["text"] = .string((reply.content[index]["text"]?.string ?? "") + text)
                return text.isEmpty ? [] : [.text(text)]
            case "thinking_delta":
                // Only progress notes arrive with text here; hidden reasoning stays empty.
                let text = delta["thinking"]?.string ?? ""
                reply.content[index]["thinking"] = .string((reply.content[index]["thinking"]?.string ?? "") + text)
                return text.isEmpty ? [] : [.text(text)]
            case "signature_delta":
                reply.content[index]["signature"] = delta["signature"]
            case "input_json_delta":
                partialInput[index, default: ""] += delta["partial_json"]?.string ?? ""
            default:
                break
            }

        case "content_block_stop":
            guard let index = event["index"]?.int, reply.content.indices.contains(index) else { break }
            if let partial = partialInput.removeValue(forKey: index), !partial.isEmpty {
                // A call cut off by the token limit doesn't parse. It's never run (see `stopReason`),
                // but it has to stay an object to be sent back.
                reply.content[index]["input"] = (try? JSON(parsing: partial)) ?? [:]
            }
            switch reply.content[index]["type"]?.string {
            case "text", "thinking": return [.textEnd]
            default: break
            }

        case "message_delta":
            if let reason = event["delta"]?["stop_reason"]?.string { reply.stopReason = reason }
            merge(event["usage"])

        case "message_stop":
            isComplete = true
            reply.content.removeAll { $0 == .null }
            if let handover = reply.content.lastIndex(where: { $0["type"]?.string == "fallback" }) {
                // The model before it declined midway. Its words stand and the next one went on from them, but
                // its calls are neither carried out nor sent back, or the same click would happen twice.
                let withdrawn = ["tool_use", "thinking", "redacted_thinking", "connector_text"]
                reply.content = reply.content[..<handover].filter { !withdrawn.contains($0["type"]?.string ?? "") } + reply.content[handover...]
            }

        case "error":
            throw APIError(status: 200, body: event)

        default:
            break
        }
        return []
    }

    /// What the reply has used so far. The API counts the output only at the end, so until then this goes by
    /// its length, at about three letters to a token.
    var usageSoFar: Usage {
        var usage = reply.usage
        let written = reply.content.reduce(0) { $0 + ($1["text"]?.string?.count ?? 0) + ($1["thinking"]?.string?.count ?? 0) }
            + partialInput.values.reduce(0) { $0 + $1.count }
        usage.output = max(usage.output, written / 3)
        return usage
    }

    private mutating func merge(_ usage: JSON?) {
        reply.usage.merge(usage)
        if usage?["iterations"]?.array?.contains(where: { $0["type"]?.string == "fallback_message" }) == true {
            reply.servedByFallback = true
        }
    }
}
