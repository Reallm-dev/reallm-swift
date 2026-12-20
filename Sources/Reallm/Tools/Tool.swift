//
//  Tool.swift
//  Reallm
//

import Foundation

/// A function the model may call. The SDK runs it when the model asks, and sends
/// what it returns back to the model.
///
/// Mark a function `@Tool` to get one, as `$functionName`. To build one by hand,
/// give the JSON schema of its arguments and a function that takes them as JSON.
public struct Tool: Sendable {
    public let name: String
    public let description: String
    let parameters: JSONValue
    /// Whether the provider must keep to the schema exactly.
    public let strict: Bool
    let call: @Sendable (Data) async throws -> ToolOutput

    /// - Parameters:
    ///   - parameters: The arguments' JSON schema, an object schema.
    ///   - call: Runs the tool with its arguments, a JSON object.
    public init(
        name: String, description: String, parameters: [String: any Sendable], strict: Bool = false,
        call: @escaping @Sendable (Data) async throws -> ToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = JSONValue(any: parameters) ?? .object(["type": .string("object")])
        self.strict = strict
        self.call = call
    }

    /// OpenAI's function definition.
    var wire: JSONValue {
        var function: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "parameters": parameters,
        ]
        if strict { function["strict"] = .bool(true) }
        return .object(["type": .string("function"), "function": .object(function)])
    }
}

/// Whether the model must call a tool. Applies to the first round of a chat; after
/// that the model decides, or the loop would never end.
public enum ToolChoice: Sendable {
    case auto
    case none
    /// Call some tool before answering.
    case required
    /// Call this tool.
    case tool(Tool)

    var wire: JSONValue {
        switch self {
        case .auto: .string("auto")
        case .none: .string("none")
        case .required: .string("required")
        case .tool(let tool):
            .object(["type": .string("function"), "function": .object(["name": .string(tool.name)])])
        }
    }
}
