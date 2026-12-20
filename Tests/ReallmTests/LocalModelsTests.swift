import Foundation
import Testing
@_spi(ReallmApple) @testable import Reallm

/// A `Chat` naming a model on the device goes to the engine registered for it, needs no
/// `Reallm.configure`, and never reaches the Reallm API.
struct LocalModelsTests {
    /// Answers "local: <last user text>", reporting one text event.
    final class EchoEngine: LocalChatEngine {
        func run(
            _ chat: Chat, responseSchema: [String: any Sendable]?, streaming: Bool,
            emit: @escaping @Sendable (ChatEvent) -> Void
        ) async throws -> ChatResponse {
            let text = responseSchema == nil ? "local: \(chat.messages.last?.text ?? "")" : #"{"answer":"structured"}"#
            emit(.text(text))
            let response = ChatResponse(
                localParts: [.output(text)], messages: [.local(role: .assistant, text: text)],
                inputTokens: 1, outputTokens: 2
            )
            emit(.done(response))
            return response
        }
    }

    static let model = "@apple/test-echo"

    init() {
        LocalModels.register(prefix: Self.model, engine: EchoEngine())
    }

    @Test func invokeRunsOnTheEngineWithoutConfiguration() async throws {
        let reply = try await Chat(messages: [.user("Hi")], model: Self.model).invoke()
        #expect(reply.output == "local: Hi")
        #expect(reply.usage == ChatResponse.Usage(inputTokens: 1, outputTokens: 2))
    }

    @Structured struct Answer: Equatable {
        let answer: String
    }

    @Test func structuredRepliesDecodeTheEnginesJSON() async throws {
        let answer = try await Chat(messages: [.user("Hi")], model: Self.model).invoke(as: Answer.self)
        #expect(answer == Answer(answer: "structured"))
    }

    @Test func streamYieldsTheEnginesEvents() async throws {
        var pieces: [String] = []
        for try await piece in Chat(messages: [.user("Hi")], model: Self.model).stream().text {
            pieces.append(piece)
        }
        #expect(pieces == ["local: Hi"])
    }

    @Test func anAppleIdWithoutAnEngineSaysToAddReallmApple() throws {
        #expect(throws: ReallmError.unsupportedByAppleModel(
            "@apple/on-device runs on the device: add the ReallmApple library and use .appleOnDevice or .applePrivateCloud."
        )) {
            _ = try LocalModels.engine(for: "@apple/on-device", among: [:])
        }
        // A narrower registration wins over a wider one.
        let narrow = EchoEngine(), wide = EchoEngine()
        let found = try LocalModels.engine(for: "@apple/x-1", among: ["@apple/": wide, "@apple/x": narrow])
        #expect(found as? EchoEngine === narrow)
    }

    @Test func cloudModelsAreUntouched() throws {
        #expect(try LocalModels.engine(for: "alias-smart") == nil)
        #expect(try LocalModels.engine(for: nil) == nil)
        #expect(try LocalModels.engine(for: "apple/on-device") == nil)
    }
}
