//
//  AppleEngine.swift
//  ReallmApple
//

import Foundation
@_spi(ReallmApple) import Reallm
#if canImport(FoundationModels) && !os(tvOS)
import FoundationModels
#endif

/// Runs a `Chat` whose model is one of Apple's, through Apple's `LanguageModelSession`:
/// a fresh session per request, built from the chat's messages, with its tools wrapped as
/// Apple's tools. Apple's session runs the tool loop; the events, messages and parts come
/// out the same as for a cloud model.
struct AppleEngine: LocalChatEngine {
    /// Registers the engine with the SDK. Touched by every public entry point of this module.
    static let registerOnce: Void = {
        LocalModels.register(prefix: LocalModels.applePrefix, engine: AppleEngine())
        // Reports left from an earlier launch go now.
        RunReporter.shared.sendSoon()
    }()

    func run(
        _ chat: Chat, responseSchema: [String: any Sendable]?, streaming: Bool,
        emit: @escaping @Sendable (ChatEvent) -> Void
    ) async throws -> ChatResponse {
        let target = try AppleTarget(id: chat.model ?? "")
        let record = RunRecord(model: target.kind, stream: streaming)
        do {
            if case .unavailable(let reason) = AppleAvailability.current(target.kind) {
                record.unavailable(reason)
                throw ReallmError.appleModelUnavailable(reason)
            }
            #if canImport(FoundationModels) && !os(tvOS)
            guard #available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *) else {
                throw ReallmError.appleModelUnavailable(.systemTooOld)
            }
            let response = try await AppleRun(
                chat: chat, target: target, responseSchema: responseSchema, record: record, emit: emit
            ).run()
            record.finish(outcome: .ok)
            return response
            #else
            throw ReallmError.appleModelUnavailable(.systemTooOld)
            #endif
        } catch {
            record.finish(error: error)
            throw error
        }
    }
}

/// For tests on OS 27: take the 26.4 path (no session usage, counted tokens, no reasoning
/// stream), which otherwise only runs where no device of ours does.
enum AppleTesting {
    nonisolated(unsafe) static var usesOS26Path = false
}

/// Which Apple model an id names, with its options.
struct AppleTarget: Sendable {
    let kind: AppleModel.Kind
    let permissiveGuardrails: Bool

    init(id: String) throws {
        let parts = id.split(separator: "?", maxSplits: 1).map(String.init)
        switch (parts.first, parts.count > 1 ? parts[1] : nil) {
        case (AppleModel.Kind.onDevice.id, nil): (kind, permissiveGuardrails) = (.onDevice, false)
        case (AppleModel.Kind.onDevice.id, "guardrails=permissive"): (kind, permissiveGuardrails) = (.onDevice, true)
        case (AppleModel.Kind.privateCloud.id, nil): (kind, permissiveGuardrails) = (.privateCloud, false)
        default:
            throw ReallmError.unsupportedByAppleModel(
                "the model \(id). Apple's models are .appleOnDevice (\(AppleModel.Kind.onDevice.id)) "
                    + "and .applePrivateCloud (\(AppleModel.Kind.privateCloud.id))."
            )
        }
    }
}

#if canImport(FoundationModels) && !os(tvOS)

/// One request to Apple's model.
@available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *)
struct AppleRun {
    let chat: Chat
    let target: AppleTarget
    let responseSchema: [String: any Sendable]?
    let record: RunRecord
    let emit: @Sendable (ChatEvent) -> Void

    func run() async throws -> ChatResponse {
        let conversation = try AppleConversation(messages: chat.messages)
        let useTools: Bool
        switch chat.toolChoice {
        case .required?, .tool?:
            throw ReallmError.unsupportedByAppleModel("forcing a tool call (toolChoice). Use .auto, or .none.")
        case .none?: useTools = false
        case .auto?, nil: useTools = true
        }
        let state = RunState(maxToolRounds: chat.maxToolRounds, record: record, emit: emit)
        let tools: [any FoundationModels.Tool] = useTools ? try chat.tools.map { tool in
            AppleTool(
                name: tool.name, description: tool.description,
                parameters: try AppleSchema.generationSchema(from: tool.parametersObject, name: tool.name),
                tool: tool, state: state
            )
        } : []
        let schema = try responseSchema.map { try AppleSchema.generationSchema(from: $0, name: "Output") }
        let prompt = try conversation.promptContent()
        let session = try makeSession(tools: tools, transcript: conversation.transcript(tools: tools))
        let options = GenerationOptions(temperature: chat.temperature, maximumResponseTokens: chat.maxTokens)

        do {
            var usage: Usage?
            if let schema {
                var last: GeneratedContent?
                if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *), !AppleTesting.usesOS26Path {
                    for try await snapshot in session.streamResponse(
                        to: prompt, schema: schema, options: options, contextOptions: contextOptions()
                    ) {
                        state.firstOutput()
                        state.reasoning(in: snapshot.transcriptEntries)
                        last = snapshot.rawContent
                        usage = Usage(snapshot.usage)
                    }
                } else {
                    for try await snapshot in session.streamResponse(to: prompt, schema: schema, options: options) {
                        state.firstOutput()
                        last = snapshot.rawContent
                    }
                }
                state.text(fullText: last?.jsonString ?? "")
            } else if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *), !AppleTesting.usesOS26Path {
                for try await snapshot in session.streamResponse(
                    to: prompt, options: options, contextOptions: contextOptions()
                ) {
                    state.reasoning(in: snapshot.transcriptEntries)
                    state.text(fullText: snapshot.content)
                    usage = Usage(snapshot.usage)
                }
            } else {
                for try await snapshot in session.streamResponse(to: prompt, options: options) {
                    state.text(fullText: snapshot.content)
                }
            }
            let tokens: Usage
            if let usage {
                tokens = usage
            } else {
                tokens = await countedUsage(conversation: conversation, tools: tools, answer: state.answerText)
            }
            record.tokens = tokens
            let response = state.finish(inputTokens: tokens.input, outputTokens: tokens.output)
            emit(.done(response))
            return response
        } catch {
            let underlying = (error as? LanguageModelSession.ToolCallError)?.underlyingError ?? error
            let mapped = Task.isCancelled ? CancellationError() : AppleErrors.map(underlying)
            if mapped as? ReallmError == .blocked { record.blockedBy = AppleErrors.blockedCode(of: underlying) }
            // Once a tool has run, the caller needs what happened, not just that it failed.
            if !Task.isCancelled, let messages = state.messagesIfToolsRan() {
                throw ChatInterrupted(localMessages: messages, underlying: mapped)
            }
            throw mapped
        }
    }

    private func makeSession(tools: [any FoundationModels.Tool], transcript: Transcript) throws -> LanguageModelSession {
        switch target.kind {
        case .onDevice:
            #if os(watchOS)
            throw ReallmError.appleModelUnavailable(.systemTooOld)
            #else
            let model = SystemLanguageModel(
                useCase: .general, guardrails: target.permissiveGuardrails ? .permissiveContentTransformations : .default
            )
            return LanguageModelSession(model: model, tools: tools, transcript: transcript)
            #endif
        case .privateCloud:
            guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
                throw ReallmError.appleModelUnavailable(.systemTooOld)
            }
            return LanguageModelSession(model: PrivateCloudComputeLanguageModel(), tools: tools, transcript: transcript)
        }
    }

    /// Private Cloud Compute's reasoning, from `Chat.effort`. The on-device model doesn't reason.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    private func contextOptions() -> ContextOptions {
        guard target.kind == .privateCloud, let effort = chat.effort else { return ContextOptions() }
        let level: ContextOptions.ReasoningLevel? = switch effort {
        case .low, .minimal: .light
        case .medium: .moderate
        case .high, .xhigh, .max: .deep
        case .off: nil
        }
        record.reasoningLevel = level.map { String(describing: $0) }
        return ContextOptions(reasoningLevel: level)
    }

    struct Usage: Sendable {
        var input: Int
        var cached: Int?
        var output: Int
        var reasoning: Int?

        init(input: Int, cached: Int? = nil, output: Int, reasoning: Int? = nil) {
            self.input = input
            self.cached = cached
            self.output = output
            self.reasoning = reasoning
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        init(_ usage: LanguageModelSession.Usage) {
            self.init(
                input: usage.input.totalTokenCount, cached: usage.input.cachedTokenCount,
                output: usage.output.totalTokenCount, reasoning: usage.output.reasoningTokenCount
            )
        }
    }

    /// Below OS 27 the session reports no usage: Apple's token counter measures it instead.
    private func countedUsage(conversation: AppleConversation, tools: [any FoundationModels.Tool], answer: String) async -> Usage {
        #if os(watchOS)
        return Usage(input: 0, output: 0)
        #else
        let model = SystemLanguageModel.default
        let history = conversation.transcript(tools: tools)
        let input = (try? await model.tokenCount(for: Array(history))) ?? 0
        let prompt = (try? await model.tokenCount(for: conversation.prompt.text)) ?? 0
        let output = (try? await model.tokenCount(for: answer)) ?? 0
        return Usage(input: input + prompt, output: output)
        #endif
    }
}

/// A Reallm tool as Apple's: Apple's session calls it, and it reports the call as the tool loop would.
@available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *)
struct AppleTool: FoundationModels.Tool {
    typealias Arguments = GeneratedContent
    typealias Output = String

    let name: String
    let description: String
    let parameters: GenerationSchema
    let tool: ReallmTool
    let state: RunState

    func call(arguments: GeneratedContent) async throws -> String {
        let json = arguments.jsonString
        let request = try state.startCall(name: name, arguments: json)
        let outcome: ToolCall.Outcome
        do {
            outcome = .output(try await tool.run(arguments: Data(json.utf8)))
        } catch is CancellationError where Task.isCancelled {
            throw CancellationError()
        } catch {
            outcome = .failed(ToolCall.describe(error))
        }
        let call = state.finishCall(request, outcome: outcome)
        return Message.result(of: call).text
    }
}

/// What a request has produced so far: text, reasoning, tool rounds. Apple's session calls
/// tools from its own tasks, so everything here is behind a lock, and events go out after it.
@available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *)
final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private let maxToolRounds: Int
    private let record: RunRecord
    private let emit: @Sendable (ChatEvent) -> Void

    private var added: [Message] = []
    private var parts: [ChatResponse.Part] = []
    private var text = ""
    private var reasoningText = ""
    private var lastSnapshot = ""
    private var reasoningSeen: [String: Int] = [:]
    private var round: [(request: ToolCall.Request, call: ToolCall?)] = []
    private var roundText = ""
    private var roundReasoning = ""
    private var running = 0
    private var rounds = 0
    private var snapshotsSinceRound = false

    init(maxToolRounds: Int, record: RunRecord, emit: @escaping @Sendable (ChatEvent) -> Void) {
        self.maxToolRounds = maxToolRounds
        self.record = record
        self.emit = emit
    }

    func firstOutput() {
        record.firstOutput()
    }

    /// The answer so far, as Apple's cumulative snapshot has it: only what's new goes out.
    func text(fullText: String) {
        lock.lock()
        let piece: String
        if fullText.hasPrefix(lastSnapshot) {
            piece = String(fullText.dropFirst(lastSnapshot.count))
        } else if !snapshotsSinceRound {
            // After a tool round, a snapshot starts the next part of the answer afresh.
            piece = fullText
        } else {
            let common = fullText.commonPrefix(with: lastSnapshot)
            piece = String(fullText.dropFirst(common.count))
        }
        lastSnapshot = fullText
        snapshotsSinceRound = true
        text += piece
        lock.unlock()
        guard !piece.isEmpty else { return }
        record.firstOutput()
        emit(.text(piece))
    }

    /// Reasoning entries in an OS 27 snapshot, each emitted once as it grows.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    func reasoning(in entries: ArraySlice<Transcript.Entry>) {
        var pieces: [String] = []
        lock.lock()
        for entry in entries {
            guard case .reasoning(let reasoning) = entry else { continue }
            let full = reasoning.segments.compactMap { segment -> String? in
                if case .text(let text) = segment { return text.content }
                return nil
            }.joined()
            let seen = reasoningSeen[reasoning.id] ?? 0
            guard full.count > seen else { continue }
            let piece = String(full.dropFirst(seen))
            reasoningSeen[reasoning.id] = full.count
            reasoningText += piece
            pieces.append(piece)
        }
        lock.unlock()
        for piece in pieces { emit(.thinking(piece)) }
    }

    var answerText: String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }

    // MARK: Tools

    struct RoundsExceeded: Error {}

    /// A call is a new round when no call of the current one is still running.
    func startCall(name: String, arguments: String) throws -> ToolCall.Request {
        var events: [ChatEvent] = []
        lock.lock()
        if round.isEmpty || running == 0 {
            if let finished = closeRound() { events.append(.roundFinished(finished)) }
            rounds += 1
            roundText = text
            roundReasoning = reasoningText
            text = ""
            reasoningText = ""
            lastSnapshot = ""
            snapshotsSinceRound = false
        }
        let request = ToolCall.Request(localID: "call_" + UUID().uuidString, name: name, arguments: arguments)
        let exceeded = rounds > maxToolRounds
        if exceeded {
            let call = ToolCall(localRequest: request, outcome: .failed("Not run: the reply reached its limit of tool rounds."))
            round.append((request, call))
            _ = closeRound()
        } else {
            round.append((request, nil))
            running += 1
        }
        record.toolCalls += 1
        lock.unlock()
        for event in events { emit(event) }
        if exceeded { throw ReallmError.toolRoundsExceeded(limit: maxToolRounds) }
        emit(.toolStarted(ToolCall(localRequest: request)))
        return request
    }

    func finishCall(_ request: ToolCall.Request, outcome: ToolCall.Outcome) -> ToolCall {
        let call = ToolCall(localRequest: request, outcome: outcome)
        lock.lock()
        if let index = round.firstIndex(where: { $0.request.id == request.id }) {
            round[index].call = call
        }
        running -= 1
        lock.unlock()
        emit(.toolFinished(call))
        return call
    }

    /// Moves the current round into the reply: its reasoning, text, calls, and their results.
    /// Called with the lock held.
    private func closeRound() -> [Message]? {
        guard !round.isEmpty else { return nil }
        if !roundReasoning.isEmpty { parts.append(.reasoning(roundReasoning)) }
        if !roundText.isEmpty { parts.append(.output(roundText)) }
        added.append(.local(role: .assistant, text: roundText, toolCalls: round.map(\.request)))
        for (request, call) in round {
            let finished = call ?? ToolCall(localRequest: request, outcome: nil)
            parts.append(.toolCall(finished))
            added.append(.result(of: finished))
        }
        round = []
        roundText = ""
        roundReasoning = ""
        record.toolRounds = rounds
        return added
    }

    /// The whole reply, once Apple's stream has ended.
    func finish(inputTokens: Int, outputTokens: Int) -> ChatResponse {
        var events: [ChatEvent] = []
        lock.lock()
        if let finished = closeRound() { events.append(.roundFinished(finished)) }
        if !reasoningText.isEmpty { parts.append(.reasoning(reasoningText)) }
        if !text.isEmpty { parts.append(.output(text)) }
        added.append(.local(role: .assistant, text: text))
        let response = ChatResponse(localParts: parts, messages: added, inputTokens: inputTokens, outputTokens: outputTokens)
        lock.unlock()
        for event in events { emit(event) }
        return response
    }

    /// What the reply added, when a tool has run; nil otherwise.
    func messagesIfToolsRan() -> [Message]? {
        lock.lock()
        defer { lock.unlock() }
        let ran = round.contains { $0.call != nil } || added.contains { $0.role == .tool }
        guard ran else { return nil }
        // Every call needs a result, or the history can't be sent again.
        var messages = added
        if !round.isEmpty {
            messages.append(.local(role: .assistant, text: roundText, toolCalls: round.map(\.request)))
            for (request, call) in round {
                messages.append(.result(of: call ?? ToolCall(localRequest: request, outcome: .failed("The reply stopped before the tool finished."))))
            }
        }
        return messages
    }
}

#endif
