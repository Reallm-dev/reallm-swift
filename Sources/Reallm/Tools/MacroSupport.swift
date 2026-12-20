//
//  MacroSupport.swift
//  Reallm
//

import Foundation

/// For code the `@Tool` and `@Structured` macros write. Not meant to be called directly.
public enum _ToolSchema {
    public typealias Schema = [String: any Sendable]

    public static func string() -> Schema { ["type": "string"] }
    public static func integer() -> Schema { ["type": "integer"] }
    public static func number() -> Schema { ["type": "number"] }
    public static func boolean() -> Schema { ["type": "boolean"] }
    /// Dates go as ISO-8601 text, as structured replies and tool arguments decode them.
    public static func date() -> Schema { ["type": "string", "format": "date-time"] }

    public static func array(_ items: Schema) -> Schema {
        ["type": "array", "items": items]
    }

    /// The schema, or null.
    public static func nullable(_ schema: Schema) -> Schema {
        if let type = schema["type"] as? String, schema["enum"] == nil, !["object", "array"].contains(type) {
            var nullable = schema
            nullable["type"] = [type, "null"]
            return nullable
        }
        return ["anyOf": [schema, ["type": "null"] as Schema]]
    }

    public static func describe(_ schema: Schema, _ description: String) -> Schema {
        if schema["anyOf"] != nil || schema["type"] == nil {
            // A description beside anyOf, not inside one branch.
            return schema.merging(["description": description]) { _, new in new }
        }
        var described = schema
        described["description"] = description
        return described
    }

    /// An object with these properties, in order, every one required.
    public static func object(_ properties: [(String, Schema)]) -> Schema {
        var fields: Schema = [:]
        for (name, schema) in properties { fields[name] = schema }
        return [
            "type": "object",
            "properties": fields,
            "required": properties.map(\.0),
            "additionalProperties": false,
        ]
    }

    public static func enumeration(_ values: [String]) -> Schema {
        ["type": "string", "enum": values]
    }
}

/// A tool's arguments, for code the `@Tool` macro writes.
public struct _ToolArguments: Sendable {
    let fields: [String: JSONValue]

    /// One argument; a missing one reads as null, so only an optional type accepts it.
    /// Dates are ISO-8601 text.
    public func value<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        do {
            return try Bridge.structuredDecoder.decode(type, from: try (fields[name] ?? .null).data())
        } catch let error as DecodingError {
            throw _ToolArgumentError(name: name, underlying: error)
        }
    }
}

struct _ToolArgumentError: Error, LocalizedError {
    let name: String
    let underlying: DecodingError

    var errorDescription: String? {
        switch underlying {
        case .valueNotFound: "The argument `\(name)` is missing."
        default: "The argument `\(name)` doesn't match its type."
        }
    }
}

/// For code the `@Tool` macro writes. Not meant to be called directly.
public enum _ToolCalling {
    /// A tool's arguments, a JSON object, ready to read one by one.
    public static func arguments(_ data: Data) throws -> _ToolArguments {
        let value = data.isEmpty ? JSONValue.object([:]) : try JSONValue(parsing: data)
        guard case .object(let fields) = value else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The arguments aren't a JSON object."))
        }
        return _ToolArguments(fields: fields)
    }

    // Async, so the generated call is always `try await output(…)`: that covers a tool
    // isolated to an actor without a warning for one that isn't.
    public static func output(_ value: String) async throws -> ToolOutput { ToolOutput(value) }
    public static func output(_ value: ToolOutput) async throws -> ToolOutput { value }
    public static func output(_ value: Void) async throws -> ToolOutput { .done }
    public static func output<T: Encodable>(_ value: T) async throws -> ToolOutput { try .json(value) }
}

// What the macros' code names, through the `Reallm` enum: in an app, `Reallm.` means
// that enum, not the module, and these names can't clash with the app's own types.
extension Reallm {
    public typealias _MacroStructured = Structured
    public typealias _MacroTool = Tool
    public typealias _MacroSchema = _ToolSchema
    public typealias _MacroCalling = _ToolCalling
    public typealias _MacroArguments = _ToolArguments
}
