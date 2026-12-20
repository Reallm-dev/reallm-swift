//
//  ToolCall.swift
//  Reallm
//

import Foundation

/// One call the model made to a tool, and how it went.
public struct ToolCall: Sendable, Equatable {
    /// What the model asked for: which tool, with which arguments.
    public struct Request: Sendable, Equatable, Codable {
        public let id: String
        public let name: String
        /// The arguments as the model wrote them, a JSON object.
        public let arguments: String

        var wire: JSONValue {
            .object([
                "id": .string(id),
                "type": .string("function"),
                "function": .object(["name": .string(name), "arguments": .string(arguments)]),
            ])
        }
    }

    public enum Outcome: Sendable, Equatable {
        case output(ToolOutput)
        /// The tool threw, its arguments didn't decode, or the model named a tool the
        /// chat doesn't have. The model is told, and can try again or explain.
        case failed(String)
    }

    public let id: String
    public let name: String
    public let arguments: String
    /// Nil while the tool runs.
    public let outcome: Outcome?

    init(_ request: Request, outcome: Outcome? = nil) {
        id = request.id
        name = request.name
        arguments = request.arguments
        self.outcome = outcome
    }
}
