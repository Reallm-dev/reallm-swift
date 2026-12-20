//
//  ChatEvent.swift
//  Reallm
//

import Foundation

/// What `Chat.stream()` reports as a reply happens.
public enum ChatEvent: Sendable {
    /// A piece of the model's reasoning.
    case thinking(String)
    /// A piece of the answer.
    case text(String)
    /// The model asked for a tool, which is now running.
    case toolStarted(ToolCall)
    /// A tool finished, with its output or what went wrong.
    case toolFinished(ToolCall)
    /// A round of tool calls is done. Holds every message the reply has added so far,
    /// so a consumer that stops early still has them.
    case roundFinished([Message])
    /// The whole reply, including `messages`.
    case done(ChatResponse)
}

extension AsyncThrowingStream where Element == ChatEvent, Failure == Error {
    /// Only the answer's text, as it is written.
    public var text: AsyncThrowingStream<String, Error> {
        AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await event in self {
                        if case .text(let piece) = event { continuation.yield(piece) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
