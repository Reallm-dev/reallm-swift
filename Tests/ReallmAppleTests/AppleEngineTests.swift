#if canImport(FoundationModels)
import Foundation
import FoundationModels
import Testing
@_spi(ReallmApple) @testable import Reallm
@testable import ReallmApple

/// Collects a run's events.
final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ChatEvent] = []
    var all: [ChatEvent] { lock.lock(); defer { lock.unlock() }; return stored }
    func add(_ event: ChatEvent) { lock.lock(); stored.append(event); lock.unlock() }
}

struct AppleEngineTests {
    @Test func idsNameTheModelAndItsOptions() throws {
        #expect(try AppleTarget(id: .appleOnDevice).kind == .onDevice)
        #expect(try AppleTarget(id: .appleOnDevice).permissiveGuardrails == false)
        #expect(try AppleTarget(id: .appleOnDevice(guardrails: .permissiveContentTransformations)).permissiveGuardrails)
        #expect(try AppleTarget(id: .applePrivateCloud).kind == .privateCloud)
        #expect(throws: ReallmError.unsupportedByAppleModel(
            "the model @apple/on-devce. Apple's models are .appleOnDevice (@apple/on-device) and .applePrivateCloud (@apple/private-cloud)."
        )) {
            _ = try AppleTarget(id: "@apple/on-devce")
        }
    }

    @Test func aTypoInAnAppleIdIsCaughtOnTheDevice() async {
        _ = String.appleOnDevice
        await #expect(throws: ReallmError.self) {
            _ = try await Chat(messages: [.user("Hi")], model: "@apple/on-devce").invoke()
        }
    }

    @Test func forcingAToolIsRefused() async {
        let tool = Tool(name: "t", description: "d", parameters: ["type": "object", "properties": [String: any Sendable]()]) { _ in .done }
        guard Reallm.Apple.onDevice.isAvailable else { return }
        await #expect(throws: ReallmError.unsupportedByAppleModel("forcing a tool call (toolChoice). Use .auto, or .none.")) {
            _ = try await Chat(messages: [.user("Hi")], model: .appleOnDevice, tools: [tool], toolChoice: .required).invoke()
        }
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func roundsTextAndResultsBecomeMessages() throws {
        let events = Events()
        let record = RunRecord(model: .onDevice, stream: true)
        let state = RunState(maxToolRounds: 2, record: record, emit: events.add)
        state.text(fullText: "Let me")
        state.text(fullText: "Let me check.")
        let first = try state.startCall(name: "weather", arguments: #"{"city":"Kyiv"}"#)
        let second = try state.startCall(name: "weather", arguments: #"{"city":"Lviv"}"#)   // same round: first still runs
        _ = state.finishCall(first, outcome: .output(ToolOutput("12°C")))
        _ = state.finishCall(second, outcome: .failed("No data."))
        state.text(fullText: "It's 12°C in Kyiv.")
        let response = state.finish(inputTokens: 10, outputTokens: 5)

        #expect(response.output == "It's 12°C in Kyiv.")
        #expect(response.messages.map(\.role) == [.assistant, .tool, .tool, .assistant])
        #expect(response.messages[0].text == "Let me check.")
        #expect(response.messages[0].toolCalls.map(\.id) == [first.id, second.id])
        #expect(response.messages[1].toolCallId == first.id)
        #expect(response.messages[2].text == "Error: No data.")
        #expect(response.messages[2].isError)
        #expect(response.toolCalls.count == 2)
        #expect(response.usage == .init(inputTokens: 10, outputTokens: 5))
        #expect(record.toolRounds == 1)
        #expect(record.toolCalls == 2)

        let texts = events.all.compactMap { event -> String? in
            if case .text(let piece) = event { return piece }
            return nil
        }
        #expect(texts == ["Let me", " check.", "It's 12°C in Kyiv."])
        #expect(events.all.contains { if case .roundFinished = $0 { true } else { false } })
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func tooManyRoundsStopsTheReplyWithEveryCallAnswered() throws {
        let state = RunState(maxToolRounds: 1, record: RunRecord(model: .onDevice, stream: false), emit: { _ in })
        let first = try state.startCall(name: "t", arguments: "{}")
        _ = state.finishCall(first, outcome: .output(.done))
        #expect(throws: ReallmError.toolRoundsExceeded(limit: 1)) {
            _ = try state.startCall(name: "t", arguments: "{}")
        }
        let messages = try #require(state.messagesIfToolsRan())
        #expect(messages.map(\.role) == [.assistant, .tool, .assistant, .tool])
        #expect(messages[3].text == "Error: Not run: the reply reached its limit of tool rounds.")
    }
}

// MARK: Live, on this Mac's on-device model

@Structured struct Capital: Equatable {
    let country: String
    let city: String
}

/// Looks up today's temperature in a city, in °C.
@Tool
func temperature(city: String) async throws -> String {
    city.lowercased().contains("kyiv") ? "12" : "20"
}

struct AppleLiveTests {
    static var available: Bool {
        let ok = Reallm.Apple.onDevice.isAvailable
        if !ok { print("Skipping live Apple model tests: \(Reallm.Apple.onDevice.availability)") }
        return ok
    }

    @Test(.enabled(if: available), .timeLimit(.minutes(2)))
    func buffered() async throws {
        let reply = try await Chat(
            messages: [.system("Answer in one word."), .user("What colour is a clear daytime sky?")], model: .appleOnDevice
        ).invoke()
        print("on-device buffered:", reply.output, reply.usage)
        #expect(!reply.output.isEmpty)
        #expect(reply.messages.last?.role == .assistant)
        #expect(reply.usage.inputTokens > 0)
    }

    @Test(.enabled(if: available), .timeLimit(.minutes(2)))
    func streamed() async throws {
        var pieces: [String] = []
        var done: ChatResponse?
        for try await event in Chat(messages: [.user("Count from one to five in words.")], model: .appleOnDevice).stream() {
            switch event {
            case .text(let piece): pieces.append(piece)
            case .done(let response): done = response
            default: break
            }
        }
        print("on-device streamed pieces:", pieces.count, pieces.joined())
        let response = try #require(done)
        #expect(pieces.joined() == response.output)
        #expect(!response.output.isEmpty)
    }

    @Test(.enabled(if: available), .timeLimit(.minutes(2)))
    func structured() async throws {
        let capital = try await Chat(messages: [.user("The capital of France.")], model: .appleOnDevice).invoke(as: Capital.self)
        print("on-device structured:", capital)
        #expect(capital.city.localizedCaseInsensitiveContains("paris"))
    }

    @Test(.enabled(if: available), .timeLimit(.minutes(2)))
    func toolLoop() async throws {
        let events = Events()
        var reply: ChatResponse?
        for try await event in Chat(
            messages: [.user("What's the temperature in Kyiv today? Use the tool.")], model: .appleOnDevice, tools: [$temperature]
        ).stream() {
            events.add(event)
            if case .done(let response) = event { reply = response }
        }
        let response = try #require(reply)
        print("on-device tools:", response.toolCalls.map { "\($0.name)(\($0.arguments)) -> \(String(describing: $0.outcome))" }, response.output)
        #expect(response.toolCalls.first?.name == "temperature")
        #expect(response.messages.contains { $0.role == .tool })
        #expect(response.output.contains("12"))
        // The messages go back to the model unchanged on the next turn.
        let next = try await Chat(
            messages: [.user("What's the temperature in Kyiv today? Use the tool.")] + response.messages + [.user("Thanks. Reply with just OK.")],
            model: .appleOnDevice, tools: [$temperature]
        ).invoke()
        print("on-device next turn:", next.output)
        #expect(!next.output.isEmpty)
    }
}
#endif

#if canImport(FoundationModels)
/// Private Cloud Compute needs Apple's entitlement, so here it either answers or fails
/// with a ReallmError; it never hangs or crashes.
struct ApplePrivateCloudLiveTests {
    @Test(.enabled(if: Reallm.Apple.privateCloud.isAvailable), .timeLimit(.minutes(2)))
    func answersOrSaysWhy() async throws {
        do {
            let reply = try await Chat(messages: [.user("Say hello in one word.")], model: .applePrivateCloud, effort: .low).invoke()
            print("private cloud:", reply.output, reply.usage)
            #expect(!reply.output.isEmpty)
        } catch let error as ReallmError {
            print("private cloud refused:", error)
        }
    }
}
#endif
