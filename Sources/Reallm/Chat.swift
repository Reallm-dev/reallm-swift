//
//  Chat.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

public struct Chat: Sendable {
    public let messages: [Message]
    /// A model id or `alias-<slug>`, or one of Apple's models from `ReallmApple`
    /// (`.appleOnDevice`, `.applePrivateCloud`), which run on the device. Leave it out
    /// when the messages start with `.prompt(…)`: the Prompt names its own.
    public let model: String?
    public var temperature: Double?
    public var maxTokens: Int?
    /// How much the model reasons first. Mapped onto each provider's own setting.
    public var effort: Effort?
    /// A provider kind, such as `"anthropic"` or `"openrouter"`: only the project's
    /// providers of that kind are tried, with no fallback to others.
    public var provider: String?
    /// Extra tries per provider before moving to the next, 0 to 5. Overrides the project's setting.
    public var retries: Int?
    /// OpenRouter's provider routing. Used only when the request goes to OpenRouter.
    public var openRouter: OpenRouterOptions?
    /// Functions the model may call. The SDK runs them and sends their results back,
    /// round after round, until the model answers.
    public var tools: [Tool]
    /// Whether the model must call a tool first. Applies to the first round only.
    /// Some Claude models take this as a strong instruction rather than a guarantee.
    public var toolChoice: ToolChoice?
    /// How many rounds of tool calls a reply may take before it fails with
    /// `ReallmError.toolRoundsExceeded`.
    public var maxToolRounds: Int

    public init(messages: [Message], model: String? = nil,
                temperature: Double? = nil, maxTokens: Int? = nil,
                effort: Effort? = nil, provider: String? = nil, retries: Int? = nil,
                openRouter: OpenRouterOptions? = nil,
                tools: [Tool] = [], toolChoice: ToolChoice? = nil, maxToolRounds: Int = 10) {
        self.messages = messages
        self.model = model
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.effort = effort
        self.provider = provider
        self.retries = retries
        self.openRouter = openRouter
        self.tools = tools
        self.toolChoice = toolChoice
        self.maxToolRounds = maxToolRounds
    }

    /// Sends the chat and returns the whole reply, running any tools the model calls.
    /// - Throws: `ReallmError`, `URLError` for network failures, or `ChatInterrupted`
    ///   when it fails after a tool has run.
    public func invoke() async throws -> ChatResponse {
        if let engine = try LocalModels.engine(for: model) {
            return try await Bridge.shared.invoke(self, engine: engine)
        }
        return try await Bridge.shared.invoke(self, core: ReallmCore.current())
    }
    
    /// Asks for a reply shaped like `T` (a `@Structured` type), running any tools first, and decodes it.
    /// - Throws: `ReallmError`, `URLError`, or `DecodingError` when the reply does not match `T`.
    public func invoke<T: Structured>(as type: T.Type) async throws -> T {
        if let engine = try LocalModels.engine(for: model) {
            return try await Bridge.shared.invokeStructured(self, as: type, engine: engine)
        }
        return try await Bridge.shared.invokeStructured(self, as: type, core: ReallmCore.current())
    }

    /// Streams the reply as it happens: reasoning, text, each tool starting and
    /// finishing, and the whole reply at the end. Use `.text` for the text alone.
    /// The stream ends with the same errors as `invoke()`.
    public func stream() -> AsyncThrowingStream<ChatEvent, Error> {
        do {
            if let engine = try LocalModels.engine(for: model) {
                return Bridge.shared.stream(self, engine: engine)
            }
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return Bridge.shared.stream(self, core: Result { try ReallmCore.current() })
    }
}
