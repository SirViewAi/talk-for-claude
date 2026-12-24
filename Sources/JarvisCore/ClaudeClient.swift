import Foundation

/// Sends one HTTP request and hands back the response line by line. Replaced by a script in tests.
public protocol Transport: Sendable {
    func open(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, any Error>)
}

public struct URLSessionTransport: Transport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        // The API sends keep-alive events, so a minute and a half without a byte means the line is dead.
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 900
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// The API never redirects. Following one would hand the key to another server.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? { nil }
    }

    public func open(_ request: URLRequest) async throws -> (status: Int, headers: [String: String], lines: AsyncThrowingStream<String, any Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] {
            headers["\(key)".lowercased()] = "\(value)"
        }
        let lines = AsyncThrowingStream<String, any Error> { continuation in
            let task = Task {
                do {
                    try await Self.eachLine(of: bytes) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http?.statusCode ?? 0, headers, lines)
    }

    /// Not `bytes.lines`: that also breaks at U+2028 and the like, which JSON may contain as they are.
    static func eachLine<Bytes: AsyncSequence>(of bytes: Bytes, _ body: (String) -> Void) async throws where Bytes.Element == UInt8 {
        var line: [UInt8] = []
        for try await byte in bytes {
            if byte != 0x0A {
                line.append(byte)
                continue
            }
            if line.last == 0x0D { line.removeLast() }
            body(String(decoding: line, as: UTF8.self))
            line.removeAll(keepingCapacity: true)
        }
        if !line.isEmpty { body(String(decoding: line, as: UTF8.self)) }
    }
}

/// A minimal client for `POST /v1/messages`. Anthropic has no Swift SDK, so this speaks HTTP directly.
/// With a `ChatTransport` it reaches models of other providers the same way.
public struct ClaudeClient: Sendable {
    private let apiKey: String
    private let baseURL: URL
    private let transport: any Transport

    public init(apiKey: String, baseURL: URL = URL(string: "https://api.anthropic.com")!, transport: any Transport = URLSessionTransport()) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.transport = transport
    }

    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    /// Asks one word, which costs next to nothing. That shows not only whether the key is right but also
    /// whether its account has credit and may use the model.
    public func verifyKey(for model: Model) async throws {
        var question = request("v1/messages")
        question.httpMethod = "POST"
        question.httpBody = (["model": .string(model.id), "max_tokens": 16, "messages": [["role": "user", "content": "Hi"]]] as JSON).serialized()
        let (status, headers, lines) = try await transport.open(question)
        guard status != 200 else { return }
        throw APIError(status: status, body: try? JSON(parsing: try await Self.collect(lines)), headers: headers)
    }

    /// Streams one reply. `onEvent` runs for each piece of speech as it arrives.
    public func stream(
        _ body: JSON, betas: [String],
        onEvent: @Sendable (StreamEvent) async -> Void
    ) async throws -> Reply {
        var body = body
        body["stream"] = true
        var request = request("v1/messages")
        request.httpMethod = "POST"
        request.httpBody = body.serialized()
        if !betas.isEmpty { request.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta") }

        let (status, headers, lines) = try await transport.open(request)
        guard status == 200 else {
            let detail = try? JSON(parsing: try await Self.collect(lines))
            throw APIError(status: status, body: detail, headers: headers)
        }

        var assembler = MessageAssembler()
        do {
            for try await line in lines where line.hasPrefix("data:") {
                try Task.checkCancellation()
                // Garbled on the way. That is worth another try, like a lost connection.
                guard let event = try? JSON(parsing: String(line.dropFirst(5))) else { throw URLError(.networkConnectionLost) }
                for output in try assembler.consume(event) { await onEvent(output) }
                if assembler.isComplete { break }
            }
            try Task.checkCancellation()
            guard assembler.isComplete else { throw URLError(.networkConnectionLost) }
        } catch {
            await onEvent(.abandoned(assembler.usageSoFar))
            throw error
        }
        return assembler.reply
    }

    private static func collect(_ lines: AsyncThrowingStream<String, any Error>) async throws -> String {
        var text = ""
        for try await line in lines { text += line + "\n" }
        return text
    }
}
