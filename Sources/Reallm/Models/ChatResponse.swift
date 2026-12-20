//
//  ChatResponse.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

public struct ChatResponse: Sendable {
    public enum Part: Sendable, Equatable {
        case reasoning(String)
        case output(String)
        /// A tool the model called, with what it returned. Between the reasoning and
        /// output around it, in the order it happened.
        case toolCall(ToolCall)
    }

    /// What happened, in order: reasoning, tool calls, more reasoning, the answer.
    public let parts: [Part]
    /// Everything this reply added to the conversation: the assistant's turns, with
    /// their tool calls and the model's reasoning, and the tools' results. Add them to
    /// your list as they are, so the next turn keeps the model's earlier thinking.
    public let messages: [Message]
    /// Summed over every round of a reply that called tools.
    public let usage: Usage

    public struct Usage: Sendable, Equatable {
        public let inputTokens: Int
        public let outputTokens: Int
    }
}

public extension ChatResponse {
    /// The model's final text answer — the last output part.
    var output: String {
        for part in parts.reversed() {
            if case .output(let text) = part { return text }
        }
        return ""
    }

    /// The model's reasoning, if it produced any. With tools, every round's, joined.
    var reasoning: String? {
        let pieces = parts.compactMap { part -> String? in
            if case .reasoning(let text) = part { return text }
            return nil
        }
        return pieces.isEmpty ? nil : pieces.joined(separator: "\n\n")
    }

    /// The Prompt version this reply ran, in a conversation started with `.prompt(…)`.
    /// Later turns stay on it, even after a new version is published.
    var promptVersion: Int? {
        for message in messages.reversed() where message.role == .assistant {
            if let version = message.native?["prompt"]?["version"]?.int { return version }
        }
        return nil
    }

    /// The tools the model called, in order.
    var toolCalls: [ToolCall] {
        parts.compactMap { part in
            if case .toolCall(let call) = part { return call }
            return nil
        }
    }
}
