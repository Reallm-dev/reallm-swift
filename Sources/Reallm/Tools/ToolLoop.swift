//
//  ToolLoop.swift
//  Reallm
//

import Foundation

/// Runs a chat to its answer: asks the model, runs the tools it calls, sends their
/// results back, and asks again, until a reply calls no tools. Every entry point
/// (`invoke`, `invoke(as:)`, `stream`, `LiveReply`) goes through here.
///
/// Each round resends the conversation so far with every earlier assistant turn's
/// native content, and the same tools and reply format, so the model keeps its
/// earlier thinking.
struct ToolLoop: Sendable {
    let chat: Chat
    let transport: ChatTransport
    /// The structured reply format, when the chat asks for one. Sent every round.
    var responseFormat: JSONValue? = nil
    let streaming: Bool
    let emit: @Sendable (ChatEvent) -> Void

    func run() async throws -> ChatResponse {
        guard chat.model != nil || chat.messages.first?.role == .prompt else { throw ReallmError.modelRequired }
        var added: [Message] = []
        var parts: [ChatResponse.Part] = []
        var usage = ChatResponse.Usage(inputTokens: 0, outputTokens: 0)
        var toolRounds = 0
        do {
            while true {
                let body = body(history: chat.messages + added, firstRound: added.isEmpty)
                let turn = streaming ? try await streamedRound(body) : try await bufferedRound(body)
                usage = usage + turn.usage
                if !turn.reasoning.isEmpty { parts.append(.reasoning(turn.reasoning)) }
                if !turn.text.isEmpty { parts.append(.output(turn.text)) }
                added.append(Message(role: .assistant, text: turn.text, toolCalls: turn.toolCalls, native: turn.native))
                if turn.toolCalls.isEmpty { break }

                toolRounds += 1
                if toolRounds > chat.maxToolRounds {
                    // Every call needs a result, or the history can't be sent again.
                    for request in turn.toolCalls {
                        let call = ToolCall(request, outcome: .failed("Not run: the reply reached its limit of tool rounds."))
                        parts.append(.toolCall(call))
                        added.append(Self.result(of: call))
                    }
                    throw ReallmError.toolRoundsExceeded(limit: chat.maxToolRounds)
                }
                for call in try await runTools(turn.toolCalls) {
                    parts.append(.toolCall(call))
                    added.append(Self.result(of: call))
                }
                emit(.roundFinished(added))
            }
        } catch {
            // Once a tool has run, the caller needs what happened, not just that it failed.
            if !Task.isCancelled, added.contains(where: { $0.role == .tool }) {
                throw ChatInterrupted(messages: added, underlying: error)
            }
            throw error
        }
        let response = ChatResponse(parts: parts, messages: added, usage: usage)
        emit(.done(response))
        return response
    }

    // MARK: Requests

    func body(history: [Message], firstRound: Bool) -> JSONValue {
        var fields: [String: JSONValue] = ["messages": .array(history.map(\.wire))]
        if let model = chat.model { fields["model"] = .string(model) }
        if let temperature = chat.temperature { fields["temperature"] = .double(temperature) }
        if let maxTokens = chat.maxTokens { fields["max_completion_tokens"] = .number(Decimal(maxTokens)) }
        if let responseFormat { fields["response_format"] = responseFormat }
        if !chat.tools.isEmpty {
            fields["tools"] = .array(chat.tools.map(\.wire))
            if let choice = chat.toolChoice {
                fields["tool_choice"] = firstRound ? choice.wire : .string("auto")
            }
        }
        if streaming { fields["stream"] = .bool(true) }
        if let options = chat.reallmOptions { fields["reallm"] = options }
        return .object(fields)
    }

    private struct Turn {
        var text = ""
        var reasoning = ""
        var toolCalls: [ToolCall.Request] = []
        var native: JSONValue?
        var usage = ChatResponse.Usage(inputTokens: 0, outputTokens: 0)
    }

    private func bufferedRound(_ body: JSONValue) async throws -> Turn {
        let reply = try await transport.send(body)
        if !reply.reasoning.isEmpty { emit(.thinking(reply.reasoning)) }
        if !reply.text.isEmpty { emit(.text(reply.text)) }
        return Turn(
            text: reply.text, reasoning: reply.reasoning, toolCalls: reply.toolCalls,
            native: reply.native, usage: reply.usage
        )
    }

    private func streamedRound(_ body: JSONValue) async throws -> Turn {
        var turn = Turn()
        // Calls in the order they started; a stream index points at its current call.
        var fragments: [WireChunk.ToolFragment] = []
        var byIndex: [Int: Int] = [:]
        try await transport.stream(body) { chunk in
            if let reason = chunk.finishReason { try ChatTransport.check(finishReason: reason) }
            if let piece = chunk.reasoning, !piece.isEmpty {
                turn.reasoning += piece
                emit(.thinking(piece))
            }
            if let piece = chunk.text, !piece.isEmpty {
                turn.text += piece
                emit(.text(piece))
            }
            for fragment in chunk.tools {
                // A new id at a known index is a new call: some providers leave the index out.
                if let position = byIndex[fragment.index],
                   fragment.id == nil || fragments[position].id == nil || fragment.id == fragments[position].id {
                    fragments[position].id = fragment.id ?? fragments[position].id
                    fragments[position].name = fragment.name ?? fragments[position].name
                    fragments[position].arguments = (fragments[position].arguments ?? "") + (fragment.arguments ?? "")
                } else {
                    byIndex[fragment.index] = fragments.count
                    fragments.append(fragment)
                }
            }
            if let native = chunk.native { turn.native = native }
            if let usage = chunk.usage { turn.usage = usage }
        }
        turn.toolCalls = fragments.compactMap { fragment in
            guard let id = fragment.id, let name = fragment.name else { return nil }
            let arguments = fragment.arguments ?? ""
            return ToolCall.Request(id: id, name: name, arguments: arguments.isEmpty ? "{}" : arguments)
        }
        return turn
    }

    // MARK: Tools

    /// Runs a round's calls at once, reporting each as it starts and finishes. The
    /// results come back in the order the model called them.
    private func runTools(_ requests: [ToolCall.Request]) async throws -> [ToolCall] {
        for request in requests { emit(.toolStarted(ToolCall(request))) }
        let tools = chat.tools
        let emit = emit
        return try await withThrowingTaskGroup(of: (Int, ToolCall).self) { group in
            for (index, request) in requests.enumerated() {
                let tool = tools.first { $0.name == request.name }
                group.addTask {
                    let outcome: ToolCall.Outcome
                    if let tool {
                        do {
                            outcome = .output(try await tool.call(Data(request.arguments.utf8)))
                        } catch is CancellationError where Task.isCancelled {
                            // The chat itself was cancelled. A tool's own cancellation is a failure like any other.
                            throw CancellationError()
                        } catch {
                            outcome = .failed(Self.describe(error))
                        }
                    } else {
                        outcome = .failed("There is no tool called \(request.name).")
                    }
                    let call = ToolCall(request, outcome: outcome)
                    emit(.toolFinished(call))
                    return (index, call)
                }
            }
            var calls = [ToolCall?](repeating: nil, count: requests.count)
            for try await (index, call) in group { calls[index] = call }
            return calls.compactMap { $0 }
        }
    }

    static func result(of call: ToolCall) -> Message {
        switch call.outcome {
        case .output(let output)?:
            .tool(callId: call.id, output: output, isError: false)
        case .failed(let message)?:
            .tool(callId: call.id, output: ToolOutput("Error: \(message)"), isError: true)
        case nil:
            .tool(callId: call.id, output: ToolOutput("Error: the tool didn't run."), isError: true)
        }
    }

    /// A sentence the model can act on.
    static func describe(_ error: Error) -> String {
        if error is DecodingError {
            return "The arguments didn't match the tool's parameters (\(error))."
        }
        if let described = (error as? LocalizedError)?.errorDescription { return described }
        return String(describing: error)
    }
}
