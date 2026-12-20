//
//  LocalModels.swift
//  Reallm
//

import Foundation

/// Models that run on the device rather than through the Reallm API: Apple's, from the
/// `ReallmApple` add-on. Their ids start with `@apple/`, and a `Chat` naming one is
/// handed to the engine the add-on registered here instead of the tool loop.
///
/// The seam is SPI: apps use `ReallmApple`'s `.appleOnDevice` and `Reallm.Apple`, never this.
@_spi(ReallmApple)
public enum LocalModels {
    /// The prefix of every local model id. The server refuses these ids (`model_runs_on_device`).
    public static let applePrefix = "@apple/"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var engines: [String: any LocalChatEngine] = [:]

    /// Makes `engine` run every model whose id starts with `prefix`. The last one registered wins.
    public static func register(prefix: String, engine: any LocalChatEngine) {
        lock.lock()
        defer { lock.unlock() }
        engines[prefix] = engine
    }

    /// The engine for `model`, nil for a model the Reallm API runs.
    /// - Throws: `ReallmError.unsupportedByAppleModel` for an `@apple/` id no engine was registered for.
    static func engine(for model: String?) throws -> (any LocalChatEngine)? {
        lock.lock()
        let registered = engines
        lock.unlock()
        return try engine(for: model, among: registered)
    }

    static func engine(for model: String?, among engines: [String: any LocalChatEngine]) throws -> (any LocalChatEngine)? {
        guard let model, model.hasPrefix(applePrefix) else { return nil }
        // The longest prefix that matches, so a narrower registration wins.
        let engine = engines.filter { model.hasPrefix($0.key) }.max { $0.key.count < $1.key.count }?.value
        guard let engine else {
            throw ReallmError.unsupportedByAppleModel(
                "\(model) runs on the device: add the ReallmApple library and use .appleOnDevice or .applePrivateCloud."
            )
        }
        return engine
    }
}

/// Runs a chat on a model on the device.
@_spi(ReallmApple)
public protocol LocalChatEngine: Sendable {
    /// Runs `chat` to its answer, tools included, reporting each event through `emit` as it happens.
    /// - Parameters:
    ///   - responseSchema: For `invoke(as:)`: the `@Structured` type's JSON schema. The answer's text
    ///     is then that JSON, which the SDK decodes.
    ///   - streaming: Whether events are wanted as they happen (`stream()`, `LiveReply`).
    /// - Returns: The reply. It emits `.done` with it last.
    func run(
        _ chat: Chat, responseSchema: [String: any Sendable]?, streaming: Bool,
        emit: @escaping @Sendable (ChatEvent) -> Void
    ) async throws -> ChatResponse
}

/// The Reallm API, for what an add-on sends besides chat (`ReallmApple`'s run reports).
@_spi(ReallmApple)
public enum ReallmAPI {
    /// Whether `Reallm.configure` has been called.
    public static var isConfigured: Bool {
        (try? ReallmCore.current()) != nil
    }

    /// `POST /v1/<path>` with a JSON body and an entree token: the status and the body.
    /// - Throws: `ReallmError.notConfigured`, an entree token failure, or `URLError`.
    public static func post(_ path: String, body: Data) async throws -> (status: Int, body: Data) {
        let core = try ReallmCore.current()
        let token = try await core.attestation.entreeToken()
        var request = URLRequest(url: InferenceRoute(baseURL: core.baseURL).url(path: path))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: InferenceRoute.entreeTokenHeader)
        request.httpBody = body
        let (data, response) = try await core.session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

// MARK: What an engine builds replies from

@_spi(ReallmApple)
extension Message {
    /// Anything other than `.prompt`; `native` is never set on the device.
    public static func local(
        role: Role, text: String, images: [ImageInput] = [], toolCalls: [ToolCall.Request] = [],
        toolCallId: String? = nil, isError: Bool = false
    ) -> Message {
        .init(role: role, text: text, images: images, toolCalls: toolCalls, toolCallId: toolCallId, isError: isError)
    }

    /// The result message the tool loop adds for `call`, with the same wording.
    public static func result(of call: ToolCall) -> Message {
        ToolLoop.result(of: call)
    }

    /// Whether the message carries a provider's native content (the `reallm` object).
    public var hasNativeContent: Bool { native != nil }
}

@_spi(ReallmApple)
extension ToolCall.Request {
    public init(localID id: String, name: String, arguments: String) {
        self.init(id: id, name: name, arguments: arguments)
    }
}

@_spi(ReallmApple)
extension ToolCall {
    public init(localRequest request: Request, outcome: Outcome? = nil) {
        self.init(request, outcome: outcome)
    }

    /// The sentence the tool loop tells the model when a tool throws.
    public static func describe(_ error: Error) -> String {
        ToolLoop.describe(error)
    }
}

@_spi(ReallmApple)
extension ChatResponse {
    public init(localParts parts: [Part], messages: [Message], inputTokens: Int, outputTokens: Int) {
        self.init(parts: parts, messages: messages, usage: Usage(inputTokens: inputTokens, outputTokens: outputTokens))
    }
}

@_spi(ReallmApple)
extension ChatInterrupted {
    public init(localMessages messages: [Message], underlying: any Error) {
        self.init(messages: messages, underlying: underlying)
    }
}

@_spi(ReallmApple)
extension Tool {
    /// The arguments' JSON schema as Foundation values (dictionaries, arrays, strings, numbers).
    public var parametersObject: Any {
        (try? JSONEncoder().encode(parameters)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            ?? ["type": "object"]
    }

    /// Runs the tool with its arguments, a JSON object.
    public func run(arguments: Data) async throws -> ToolOutput {
        try await call(arguments)
    }
}
