//
//  Message.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

/// One message of a conversation.
///
/// Build the ones you write with `system`, `user` and `assistant`, or start from a
/// Prompt kept on the server with `prompt(_:input:version:)`. A reply's own
/// messages, with its tool calls, their results, and the model's reasoning, come
/// back in `ChatResponse.messages`: add them to your list unchanged
/// (`messages += reply.messages`) so the model keeps its earlier thinking. Messages
/// are `Codable`, so the list can be saved and restored.
public struct Message: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable {
        case system, user, assistant, tool
        /// The start of a conversation from a Prompt: the server puts the Prompt's text in its place.
        case prompt
    }

    public let role: Role
    public let text: String
    public let images: [ImageInput]
    /// The tools an assistant message asked for.
    public let toolCalls: [ToolCall.Request]
    /// The call a tool message answers.
    public let toolCallId: String?
    /// Whether a tool message reports a failure.
    public let isError: Bool
    /// The provider's own record of an assistant turn, as the server sent it. Opaque:
    /// it goes back to the server unchanged and is never shown. In a Prompt
    /// conversation it also holds the version the reply ran.
    let native: JSONValue?
    /// For a prompt message: which Prompt, the app's input, and the version asked for.
    let start: PromptStart?

    struct PromptStart: Sendable, Equatable, Codable {
        let slug: String
        let input: JSONValue
        let version: Int?
    }

    init(
        role: Role, text: String, images: [ImageInput] = [], toolCalls: [ToolCall.Request] = [],
        toolCallId: String? = nil, isError: Bool = false, native: JSONValue? = nil, start: PromptStart? = nil
    ) {
        self.role = role
        self.text = text
        self.images = images
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.isError = isError
        self.native = native
        self.start = start
    }

    /// Starts a conversation from a Prompt written in the Reallm console. The Prompt's
    /// text stays on the server: it never reaches the app.
    ///
    /// Put it first in the list. The reply's messages carry the version it ran, so
    /// later turns stay on that version when a new one is published.
    /// - Parameters:
    ///   - slug: The Prompt's name in the console, such as `"tarot-reading"`.
    ///   - input: Values for the Prompt's inputs, such as `["name": "Anna"]` or an `Encodable` struct.
    ///   - version: A published version to use instead of the live one.
    public static func prompt(_ slug: String, input: some Encodable & Sendable = [String: String](), version: Int? = nil) -> Message {
        // Input that can't be JSON goes as null, which the server answers with invalid_prompt_input.
        let encoded = (try? JSONEncoder().encode(input)).flatMap { try? JSONValue(parsing: $0) } ?? .null
        return .init(role: .prompt, text: "", start: PromptStart(slug: slug, input: encoded, version: version))
    }

    public static func system(_ text: String) -> Message {
        .init(role: .system, text: text)
    }
    public static func user(_ text: String, images: [ImageInput] = []) -> Message {
        .init(role: .user, text: text, images: images)
    }
    public static func assistant(_ text: String) -> Message {
        .init(role: .assistant, text: text)
    }

    static func tool(callId: String, output: ToolOutput, isError: Bool) -> Message {
        .init(role: .tool, text: output.text, images: output.images, toolCallId: callId, isError: isError)
    }

    private enum CodingKeys: String, CodingKey {
        case role, text, images, native
        case start = "prompt"
        case toolCalls = "tool_calls"
        case toolCallId = "tool_call_id"
        case isError = "is_error"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(Role.self, forKey: .role)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        images = try container.decodeIfPresent([ImageInput].self, forKey: .images) ?? []
        toolCalls = try container.decodeIfPresent([ToolCall.Request].self, forKey: .toolCalls) ?? []
        toolCallId = try container.decodeIfPresent(String.self, forKey: .toolCallId)
        isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        native = try container.decodeIfPresent(JSONValue.self, forKey: .native)
        start = try container.decodeIfPresent(PromptStart.self, forKey: .start)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        try container.encode(text, forKey: .text)
        if !images.isEmpty { try container.encode(images, forKey: .images) }
        if !toolCalls.isEmpty { try container.encode(toolCalls, forKey: .toolCalls) }
        try container.encodeIfPresent(toolCallId, forKey: .toolCallId)
        if isError { try container.encode(true, forKey: .isError) }
        try container.encodeIfPresent(native, forKey: .native)
        try container.encodeIfPresent(start, forKey: .start)
    }
}

extension Message {
    /// The message in OpenAI's chat format, with Reallm's `reallm` and `is_error`.
    var wire: JSONValue {
        var fields: [String: JSONValue] = ["role": .string(role.rawValue)]
        switch role {
        case .system:
            fields["content"] = .string(text)
        case .user, .tool:
            fields["content"] = Self.content(text: text, images: images)
            if role == .tool {
                fields["tool_call_id"] = .string(toolCallId ?? "")
                if isError { fields["is_error"] = .bool(true) }
            }
        case .assistant:
            fields["content"] = text.isEmpty && !toolCalls.isEmpty ? .null : .string(text)
            if !toolCalls.isEmpty {
                fields["tool_calls"] = .array(toolCalls.map(\.wire))
            }
            if let native { fields["reallm"] = native }
        case .prompt:
            fields["prompt"] = .string(start?.slug ?? "")
            fields["input"] = start?.input ?? .object([:])
            if let version = start?.version { fields["version"] = .number(Decimal(version)) }
        }
        return .object(fields)
    }

    private static func content(text: String, images: [ImageInput]) -> JSONValue {
        guard !images.isEmpty else { return .string(text) }
        var parts: [JSONValue] = [.object(["type": .string("text"), "text": .string(text)])]
        for image in images {
            parts.append(.object([
                "type": .string("image_url"),
                "image_url": .object(["url": .string(image.wireURL)]),
            ]))
        }
        return .array(parts)
    }
}
