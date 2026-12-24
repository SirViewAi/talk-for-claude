import Foundation

/// JSON that keeps object key order and number text exactly as received.
///
/// The API ties its prompt cache and the model's reasoning blocks to the exact content of earlier
/// turns, so whatever the model sent has to go back unchanged. `JSONSerialization` reorders keys.
public enum JSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([JSON])
    case object([Member])

    public struct Member: Equatable, Sendable {
        public var key: String
        public var value: JSON

        public init(_ key: String, _ value: JSON) {
            self.key = key
            self.value = value
        }
    }
}

// MARK: - Access

extension JSON {
    public subscript(key: String) -> JSON? {
        get {
            guard case .object(let members) = self else { return nil }
            return members.first { $0.key == key }?.value
        }
        set {
            guard case .object(var members) = self else { return }
            if let index = members.firstIndex(where: { $0.key == key }) {
                if let newValue { members[index].value = newValue } else { members.remove(at: index) }
            } else if let newValue {
                members.append(Member(key, newValue))
            }
            self = .object(members)
        }
    }

    public var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    public var double: Double? {
        if case .number(let text) = self { Double(text) } else { nil }
    }

    public var int: Int? {
        guard case .number(let text) = self else { return nil }
        return Int(text) ?? Double(text).flatMap { Int(exactly: $0.rounded()) }
    }

    public var bool: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    public var array: [JSON]? {
        if case .array(let value) = self { value } else { nil }
    }

    public var isObject: Bool {
        if case .object = self { true } else { false }
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(String(value)) }
    public init(floatLiteral value: Double) { self = .number(String(value)) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) { self = .object(elements.map(Member.init)) }
    public init(nilLiteral: ()) { self = .null }

    public init(_ value: String) { self = .string(value) }
    public init(_ value: Int) { self = .number(String(value)) }
}

// MARK: - Writing

extension JSON {
    public func serialized() -> Data {
        var out: [UInt8] = []
        write(to: &out)
        return Data(out)
    }

    public var text: String { String(decoding: serialized(), as: UTF8.self) }

    private func write(to out: inout [UInt8]) {
        switch self {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let value): out.append(contentsOf: (value ? "true" : "false").utf8)
        case .number(let text): out.append(contentsOf: text.utf8)
        case .string(let value): Self.write(value, to: &out)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                item.write(to: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let members):
            out.append(UInt8(ascii: "{"))
            for (index, member) in members.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                Self.write(member.key, to: &out)
                out.append(UInt8(ascii: ":"))
                member.value.write(to: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func write(_ value: String, to out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        var value = value
        value.withUTF8 { bytes in
            // Screenshots are megabytes of base64 with nothing to escape: copy runs, not bytes.
            var start = 0
            for index in bytes.indices where bytes[index] < 0x20 || bytes[index] == 0x22 || bytes[index] == 0x5C {
                out.append(contentsOf: bytes[start..<index])
                start = index + 1
                switch bytes[index] {
                case 0x22: out.append(contentsOf: #"\""#.utf8)
                case 0x5C: out.append(contentsOf: #"\\"#.utf8)
                case 0x0A: out.append(contentsOf: #"\n"#.utf8)
                case 0x0D: out.append(contentsOf: #"\r"#.utf8)
                case 0x09: out.append(contentsOf: #"\t"#.utf8)
                default: out.append(contentsOf: String(format: "\\u%04x", bytes[index]).utf8)
                }
            }
            out.append(contentsOf: bytes[start..<bytes.count])
        }
        out.append(UInt8(ascii: "\""))
    }
}

// MARK: - Reading

public struct JSONError: Error, Equatable {
    public let offset: Int
}

extension JSON {
    public init(parsing text: String) throws { try self.init(parsing: Array(text.utf8)) }
    public init(parsing data: Data) throws { try self.init(parsing: Array(data)) }

    public init(parsing bytes: [UInt8]) throws {
        var parser = Parser(bytes: bytes)
        self = try parser.document()
    }

    private struct Parser {
        let bytes: [UInt8]
        var position = 0
        var depth = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func document() throws -> JSON {
            let value = try value()
            skipSpace()
            guard position == bytes.count else { throw error }
            return value
        }

        private var error: JSONError { JSONError(offset: position) }
        private var peek: UInt8? { position < bytes.count ? bytes[position] : nil }

        private mutating func skipSpace() {
            while let byte = peek, byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { position += 1 }
        }

        private mutating func expect(_ byte: UInt8) throws {
            skipSpace()
            guard peek == byte else { throw error }
            position += 1
        }

        private mutating func literal(_ text: StaticString, _ value: JSON) throws -> JSON {
            let end = position + text.utf8CodeUnitCount
            guard end <= bytes.count,
                bytes[position..<end].elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
            else { throw error }
            position = end
            return value
        }

        private mutating func value() throws -> JSON {
            skipSpace()
            switch peek {
            case UInt8(ascii: "{"): return try object()
            case UInt8(ascii: "["): return try array()
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): return try literal("true", .bool(true))
            case UInt8(ascii: "f"): return try literal("false", .bool(false))
            case UInt8(ascii: "n"): return try literal("null", .null)
            default: return try number()
            }
        }

        private mutating func nested<T>(_ body: (inout Parser) throws -> T) throws -> T {
            depth += 1
            defer { depth -= 1 }
            guard depth < 256 else { throw error }
            return try body(&self)
        }

        private mutating func object() throws -> JSON {
            try nested { parser in
                try parser.expect(UInt8(ascii: "{"))
                var members: [Member] = []
                parser.skipSpace()
                if parser.peek == UInt8(ascii: "}") { parser.position += 1; return .object([]) }
                while true {
                    parser.skipSpace()
                    let key = try parser.string()
                    try parser.expect(UInt8(ascii: ":"))
                    members.append(Member(key, try parser.value()))
                    parser.skipSpace()
                    if parser.peek == UInt8(ascii: ",") { parser.position += 1; continue }
                    try parser.expect(UInt8(ascii: "}"))
                    return .object(members)
                }
            }
        }

        private mutating func array() throws -> JSON {
            try nested { parser in
                try parser.expect(UInt8(ascii: "["))
                var items: [JSON] = []
                parser.skipSpace()
                if parser.peek == UInt8(ascii: "]") { parser.position += 1; return .array([]) }
                while true {
                    items.append(try parser.value())
                    parser.skipSpace()
                    if parser.peek == UInt8(ascii: ",") { parser.position += 1; continue }
                    try parser.expect(UInt8(ascii: "]"))
                    return .array(items)
                }
            }
        }

        private mutating func number() throws -> JSON {
            let start = position
            while let byte = peek, (0x30...0x39).contains(byte) || "+-.eE".utf8.contains(byte) { position += 1 }
            let text = String(decoding: bytes[start..<position], as: UTF8.self)
            guard Double(text) != nil else { throw JSONError(offset: start) }
            return .number(text)
        }

        private mutating func string() throws -> String {
            guard peek == UInt8(ascii: "\"") else { throw error }
            position += 1
            var out: [UInt8] = []
            var start = position
            while let byte = peek {
                switch byte {
                case UInt8(ascii: "\""):
                    out.append(contentsOf: bytes[start..<position])
                    position += 1
                    return String(decoding: out, as: UTF8.self)
                case UInt8(ascii: "\\"):
                    out.append(contentsOf: bytes[start..<position])
                    position += 1
                    try escape(into: &out)
                    start = position
                case 0..<0x20:
                    throw error
                default:
                    position += 1
                }
            }
            throw error
        }

        private mutating func escape(into out: inout [UInt8]) throws {
            guard let byte = peek else { throw error }
            position += 1
            switch byte {
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(byte)
            case UInt8(ascii: "u"):
                var code = UInt32(try hex4())
                if (0xD800..<0xDC00).contains(code), peek == UInt8(ascii: "\\"),
                    position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: "u")
                {
                    position += 2
                    let low = UInt32(try hex4())
                    guard (0xDC00..<0xE000).contains(low) else { throw error }
                    code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                }
                out.append(contentsOf: String(Character(Unicode.Scalar(code) ?? "\u{FFFD}")).utf8)
            default: throw error
            }
        }

        private mutating func hex4() throws -> UInt16 {
            guard position + 4 <= bytes.count,
                let value = UInt16(String(decoding: bytes[position..<position + 4], as: UTF8.self), radix: 16)
            else { throw error }
            position += 4
            return value
        }
    }
}
