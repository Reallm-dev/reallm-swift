#if canImport(FoundationModels)
import Foundation
import FoundationModels
import Testing
@_spi(ReallmApple) @testable import Reallm
@testable import ReallmApple

struct AppleTranscriptTests {
    func refusal(_ messages: [Message]) -> String? {
        guard #available(macOS 26.4, iOS 26.4, visionOS 26.4, *) else { return nil }
        do {
            _ = try AppleConversation(messages: messages)
            return nil
        } catch ReallmError.unsupportedByAppleModel(let what) {
            return what
        } catch {
            return "other: \(error)"
        }
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func aConversationWithToolsBecomesEntries() throws {
        let call = ToolCall.Request(localID: "call-1", name: "weather", arguments: #"{"city":"Kyiv"}"#)
        let messages: [Message] = [
            .system("Be brief."),
            .system("Use metric units."),
            .user("Weather?"),
            .local(role: .assistant, text: "Checking.", toolCalls: [call]),
            .local(role: .tool, text: "12°C", toolCallId: "call-1"),
            .assistant("It's 12°C."),
            .user("And tomorrow?"),
        ]
        let conversation = try AppleConversation(messages: messages)
        #expect(conversation.instructions == "Be brief.\n\nUse metric units.")
        #expect(conversation.prompt.text == "And tomorrow?")

        let kinds = conversation.history.map { entry -> String in
            switch entry {
            case .prompt: "prompt"
            case .response: "response"
            case .toolCalls: "toolCalls"
            case .toolOutput: "toolOutput"
            case .instructions: "instructions"
            default: "other"
            }
        }
        #expect(kinds == ["prompt", "response", "toolCalls", "toolOutput", "response"])
        guard case .toolCalls(let calls) = conversation.history[2], let first = calls.first else {
            Issue.record("no tool calls")
            return
        }
        #expect(first.id == "call-1")
        #expect(first.toolName == "weather")
        #expect(first.arguments.jsonString.contains("Kyiv"))
        guard case .toolOutput(let output) = conversation.history[3] else {
            Issue.record("no tool output")
            return
        }
        #expect(output.id == "call-1")
        #expect(output.toolName == "weather")

        let transcript = conversation.transcript(tools: [])
        guard case .instructions = transcript.first else {
            Issue.record("the transcript doesn't start with instructions")
            return
        }
        #expect(transcript.count == 6)
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func noInstructionsAndNoToolsMeansNoInstructionsEntry() throws {
        let conversation = try AppleConversation(messages: [.user("Hi")])
        #expect(conversation.instructions == nil)
        #expect(conversation.transcript(tools: []).count == 0)
    }

    @Test func whatAppleCantTakeIsRefused() {
        #expect(refusal([]) == "a chat without messages.")
        #expect(refusal([.prompt("welcome")])
            == "Prompts. A Prompt's text stays on the Reallm server, so it only runs on cloud models.")
        #expect(refusal([.user("Hi"), .assistant("Hello")])
            == "a chat whose last message isn't from the user. Apple's model answers a user message.")
        #expect(refusal([.user("Hi"), .system("Late"), .user("Again")])
            == "system messages after the first user message.")
        #expect(refusal([.user("Look", images: [.url("https://example.com/a.png")])])
            == "images by URL. Pass the image's data (ImageInput.data).")
    }

    @Test func applesErrorsBecomeReallmsByCase() {
        #expect(AppleErrors.map(caseName: "exceededContextWindowSize", description: "d")
            == .replyFailed(code: "context_size_exceeded", message: "d"))
        #expect(AppleErrors.map(caseName: "contextSizeExceeded", description: "d")
            == .replyFailed(code: "context_size_exceeded", message: "d"))
        #expect(AppleErrors.map(caseName: "assetsUnavailable", description: "d") == .appleModelUnavailable(.notReady))
        // Apple's guardrails and refusals read like a Reallm safeguard: blocked, never why.
        #expect(AppleErrors.map(caseName: "guardrailViolation", description: "d") == .blocked)
        #expect(AppleErrors.map(caseName: "refusal", description: "d") == .blocked)
        #expect(AppleErrors.map(caseName: "networkFailure", description: "d")
            == .replyFailed(code: "network_failure", message: "d"))
        #expect(AppleErrors.map(caseName: "unsupportedGuide", description: "d") == .unsupportedByAppleModel("d"))
        #expect(AppleErrors.map(caseName: "somethingNew", description: "d") == .replyFailed(code: "apple_error", message: "d"))
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test func realAppleErrorsAreRecognised() {
        let limit = PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(resetDate: Date(timeIntervalSince1970: 0), debugDescription: "x"))
        #expect(AppleErrors.map(limit) as? ReallmError == .appleModelUnavailable(.limitReached(resetsAt: Date(timeIntervalSince1970: 0))))
        let network = PrivateCloudComputeLanguageModel.Error.networkFailure(.init(debugDescription: "offline"))
        guard case .replyFailed(let code, _)? = AppleErrors.map(network) as? ReallmError else {
            Issue.record("not mapped")
            return
        }
        #expect(code == "network_failure")
        // Apple's errors that arrive as NSErrors keep their cause in the message.
        let inner = NSError(domain: "ModelManagerServices.ModelManagerError", code: 1046)
        let outer = NSError(domain: "FoundationModels.LanguageModelError", code: -1, userInfo: [NSMultipleUnderlyingErrorsKey: [inner]])
        #expect(AppleErrors.map(outer) as? ReallmError == .replyFailed(
            code: "apple_error", message: "FoundationModels.LanguageModelError -1 ← ModelManagerServices.ModelManagerError 1046"
        ))
        // Not Apple's: left alone.
        #expect(AppleErrors.map(URLError(.timedOut)) is URLError)
    }
}
#endif
