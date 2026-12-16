import Foundation

public enum Brand {
    public static let name =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Orbit"
    public static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "org.orbit.local"
    public static let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        ?? "development"
    public static let mark = "circle.hexagongrid"
    public static let protocolVersion = 1
    public static let maxFrame = 4 * 1024 * 1024
}

public enum Wire {
    public static func encode<T: Encodable>(_ item: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(item)
    }

    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
}

/// Arbitrary data is permitted only for the outbound preview and diagnostic attributes.
/// Never interpret this value as a command.
public enum JSONValue: Sendable, Codable, Equatable {
    case string(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode([String: JSONValue].self) {
            self = .object(v)
        } else {
            self = .array(try c.decode([JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .string(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        }
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }
    public var double: Double? {
        switch self {
        case .number(let n): return n
        case .int(let n): return Double(n)
        default: return nil
        }
    }
    public subscript(_ key: String) -> JSONValue? {
        if case .object(let v) = self { return v[key] }
        return nil
    }
    public var formatted: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(self) { return String(decoding: data, as: UTF8.self) }
        return ""
    }
}
