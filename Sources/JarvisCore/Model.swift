import Foundation

/// Whose API a model is reached through.
public enum Provider: String, CaseIterable, Sendable {
    case claude, nvidia

    public var name: String { self == .claude ? "Claude" : "NVIDIA" }
    public var address: URL { URL(string: self == .claude ? "https://api.anthropic.com" : "https://integrate.api.nvidia.com")! }
    public var keysPage: URL { URL(string: self == .claude ? "https://platform.claude.com/settings/keys" : "https://build.nvidia.com/settings/api-keys")! }
}

/// A model the assistant can run on, with the request options and prices that differ between them.
public struct Model: Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let summary: String

    // USD per million tokens, platform.claude.com/docs/en/about-claude/pricing (December 2026).
    let inputPrice: Double
    let outputPrice: Double
    let cacheReadPrice: Double
    let cacheWritePrice: Double
    /// Haiku 5.5 charges five times as much for prompts longer than this.
    public private(set) var longPromptLimit: Int?

    /// Whether notes written between tool calls can be returned as text (`thinking.display: "updates"`).
    var returnsProgressNotes = true
    /// Whether the API can re-run a declined request on another model.
    var hasServerFallback = true
    public private(set) var provider = Provider.claude
    public var isFree: Bool { inputPrice == 0 }

    public static let opus = Model(
        id: "claude-opus-5-6", name: "Opus 5.6", summary: "dengeli, önerilen",
        inputPrice: 4, outputPrice: 20, cacheReadPrice: 0.20, cacheWritePrice: 5)
    public static let sonnet = Model(
        id: "claude-sonnet-5-6", name: "Sonnet 5.6", summary: "yarı fiyatına",
        inputPrice: 2, outputPrice: 10, cacheReadPrice: 0.10, cacheWritePrice: 2.5)
    public static let haiku = Model(
        id: "claude-haiku-5-5", name: "Haiku 5.5", summary: "en ucuz, basit işler için",
        inputPrice: 0.10, outputPrice: 0.50, cacheReadPrice: 0.01, cacheWritePrice: 0.125,
        longPromptLimit: 100_000, returnsProgressNotes: false, hasServerFallback: false)
    public static let fable = Model(
        id: "claude-fable-5-2", name: "Fable 5.2", summary: "en yetenekli, en pahalı",
        inputPrice: 8, outputPrice: 40, cacheReadPrice: 0.20, cacheWritePrice: 10)

    /// Not a Claude model: free to try, quick, and less capable. See `ChatTransport`.
    public static let nemotron = Model(
        id: "nvidia/nemotron-3.5-super-vl-120b-a12b", name: "Nemotron 3.5 Super", summary: "NVIDIA'da ücretsiz, daha az yetenekli",
        inputPrice: 0, outputPrice: 0, cacheReadPrice: 0, cacheWritePrice: 0,
        returnsProgressNotes: false, hasServerFallback: false, provider: .nvidia)

    public static let all = [opus, sonnet, haiku, fable, nemotron]

    public static func named(_ id: String) -> Model { all.first { $0.id == id } ?? opus }

    /// Models the API can hand a declined request to. They can't be chosen, but they are paid for.
    private static let standIns = [
        ("claude-opus-5-5", 4.0, 20.0, 0.20, 5.0), ("claude-opus-5", 5, 25, 0.50, 6.25), ("claude-opus-4-8", 5, 25, 0.50, 6.25),
        ("claude-sonnet-5-5", 2, 10, 0.10, 2.5), ("claude-sonnet-5", 2, 10, 0.20, 2.5),
    ].map { Model(id: $0.0, name: "", summary: "", inputPrice: $0.1, outputPrice: $0.2, cacheReadPrice: $0.3, cacheWritePrice: $0.4) }

    static func priced(_ id: String) -> Model? { (all + standIns).first { $0.id == id } }
}

public enum Effort: String, CaseIterable, Sendable, Identifiable {
    case low, medium, high
    public var id: String { rawValue }
}

public struct Usage: Equatable, Sendable {
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var cacheWrite = 0
    /// Every model that worked on the reply, when the first one declined. The numbers above are then only
    /// those of the last.
    var attempts: [Attempt] = []

    struct Attempt: Equatable, Sendable {
        let model: String
        let usage: Usage
    }

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    /// Everything the model read for this reply, cached or not.
    public var promptTokens: Int { input + cacheRead + cacheWrite }

    public func cost(on model: Model) -> Double {
        guard attempts.isEmpty else { return attempts.reduce(0) { $0 + $1.usage.cost(on: Model.priced($1.model) ?? model) } }
        let factor = model.longPromptLimit.map { promptTokens > $0 ? 5.0 : 1.0 } ?? 1.0
        let total =
            Double(input) * model.inputPrice + Double(output) * model.outputPrice
            + Double(cacheRead) * model.cacheReadPrice + Double(cacheWrite) * model.cacheWritePrice
        return total * factor / 1_000_000
    }

    mutating func merge(_ json: JSON?) {
        guard let json else { return }
        input = json["input_tokens"]?.int ?? input
        output = json["output_tokens"]?.int ?? output
        cacheRead = json["cache_read_input_tokens"]?.int ?? cacheRead
        cacheWrite = json["cache_creation_input_tokens"]?.int ?? cacheWrite
        if let list = json["iterations"]?.array, list.contains(where: { $0["type"]?.string == "fallback_message" }) {
            attempts = list.map { entry in
                var usage = Usage()
                usage.merge(entry)
                return Attempt(model: entry["model"]?.string ?? "", usage: usage)
            }
        }
    }
}
