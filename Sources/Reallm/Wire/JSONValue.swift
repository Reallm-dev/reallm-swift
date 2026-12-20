//
//  JSONValue.swift
//  Reallm
//

import Foundation

/// Any JSON value. Encoded with sorted keys, so the same value makes the same bytes
/// in every process: the server keeps key order, and a tool definition or an earlier
/// turn that changed between requests would cost the model its earlier thinking.
/// Numbers are `Decimal`, so a 64-bit id in a provider's native content comes back
/// exactly as it went out.
enum JSONValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case number(Decimal)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Decimal.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    init(parsing data: Data) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// From what `JSONSerialization` makes, or a dictionary built in code. Nil for
    /// anything JSON can't hold.
    init?(any value: Any) {
        switch value {
        case is NSNull: self = .null
        case let number as NSNumber:
            // NSNumber also carries Bool; CFBoolean tells them apart.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else if let decimal = number as? NSDecimalNumber {
                self = .number(decimal.decimalValue)
            } else {
                self = .double(number.doubleValue)
            }
        case let value as Bool: self = .bool(value)
        case let value as Int: self = .number(Decimal(value))
        case let value as Double: self = .double(value)
        case let value as String: self = .string(value)
        case let value as [Any]:
            var items: [JSONValue] = []
            for item in value {
                guard let converted = JSONValue(any: item) else { return nil }
                items.append(converted)
            }
            self = .array(items)
        case let value as [String: Any]:
            var fields: [String: JSONValue] = [:]
            for (key, item) in value {
                guard let converted = JSONValue(any: item) else { return nil }
                fields[key] = converted
            }
            self = .object(fields)
        default:
            return nil
        }
    }

    /// A `Double` as the shortest decimal that reads back as it (0.2, not 0.2000000000000000111).
    static func double(_ value: Double) -> JSONValue {
        .number(Decimal(string: String(value)) ?? Decimal(value))
    }

    var int: Int? {
        if case .number(let value) = self { return NSDecimalNumber(decimal: value).intValue }
        return nil
    }

    func data() throws -> Data {
        try Self.encoder.encode(self)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    subscript(key: String) -> JSONValue? {
        if case .object(let fields) = self { return fields[key] }
        return nil
    }

    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var array: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}
