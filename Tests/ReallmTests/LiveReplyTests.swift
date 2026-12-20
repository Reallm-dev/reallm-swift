import Foundation
import Testing
@testable import Reallm

/// `LiveReply` collects a streamed reply for a view: parts that grow, tools that come
/// and go, and the messages so far.
struct LiveReplyTests {
    @Test func partsGrowInPlaceAndToolsComeAndGo() async throws {
        guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
        try await LiveReplyScenarios().partsGrowInPlaceAndToolsComeAndGo()
    }

    @Test func aFailureKeepsTheMessagesSoFar() async throws {
        guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
        try await LiveReplyScenarios().aFailureKeepsTheMessagesSoFar()
    }

    @Test func aBlockedReplyTakesBackItsText() async throws {
        guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
        try await LiveReplyScenarios().aBlockedReplyTakesBackItsText()
    }

    @Test func startingAgainCancelsTheFirstReply() async throws {
        guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
        try await LiveReplyScenarios().startingAgainCancelsTheFirstReply()
    }
}

@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
@MainActor
private struct LiveReplyScenarios {
    let call = ToolCall(.init(id: "a", name: "echo", arguments: "{}"))

    func partsGrowInPlaceAndToolsComeAndGo() async throws {
        let (events, feed) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let reply = LiveReply(stream: { _ in events })
        reply.start(Chat(messages: [.user("Hi")], model: "m"))
        #expect(reply.isRunning)

        feed.yield(.thinking("Rain"))
        feed.yield(.thinking("?"))
        feed.yield(.toolStarted(call))
        try await settle { reply.runningTools.count == 1 }
        #expect(reply.parts == [.reasoning("Rain?"), .toolCall(call)])

        let done = ToolCall(.init(id: "a", name: "echo", arguments: "{}"), outcome: .output(ToolOutput("wet")))
        feed.yield(.toolFinished(done))
        feed.yield(.text("Co"))
        feed.yield(.text("at."))
        let response = ChatResponse(parts: [.output("Coat.")], messages: [.assistant("Coat.")], usage: .init(inputTokens: 1, outputTokens: 1))
        feed.yield(.done(response))
        feed.finish()
        try await settle { !reply.isRunning }

        #expect(reply.runningTools.isEmpty)
        #expect(reply.parts == [.reasoning("Rain?"), .toolCall(done), .output("Coat.")])
        #expect(reply.output == "Coat.")
        #expect(reply.messages == [.assistant("Coat.")])
        #expect(reply.error == nil)
    }

    func aFailureKeepsTheMessagesSoFar() async throws {
        let (events, feed) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let reply = LiveReply(stream: { _ in events })
        reply.start(Chat(messages: [.user("Hi")], model: "m"))
        let kept: [Message] = [.assistant("Checking."), .tool(callId: "a", output: ToolOutput("wet"), isError: false)]
        feed.yield(.roundFinished(kept))
        feed.finish(throwing: ChatInterrupted(messages: kept, underlying: ReallmError.invalidResponse))
        try await settle { !reply.isRunning }

        #expect(reply.messages == kept)
        #expect((reply.error as? ChatInterrupted)?.underlying as? ReallmError == .invalidResponse)
    }

    func aBlockedReplyTakesBackItsText() async throws {
        let (events, feed) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let reply = LiveReply(stream: { _ in events })
        reply.start(Chat(messages: [.user("Hi")], model: "m"))
        let call = ToolCall(.init(id: "a", name: "weather", arguments: "{}"), outcome: .output(ToolOutput("wet")))
        let kept: [Message] = [.assistant("Checking."), .tool(callId: "a", output: ToolOutput("wet"), isError: false)]
        feed.yield(.text("Checking."))
        feed.yield(.toolStarted(call))
        feed.yield(.toolFinished(call))
        feed.yield(.roundFinished(kept))
        feed.yield(.thinking("Hmm"))
        feed.yield(.text("Here is how to"))
        try await settle { reply.output == "Here is how to" }
        feed.finish(throwing: ChatInterrupted(messages: kept, underlying: ReallmError.blocked))
        try await settle { !reply.isRunning }

        #expect(reply.isBlocked)
        #expect(reply.parts == [.output("Checking."), .toolCall(call)])
        #expect(reply.messages == kept)
    }

    func startingAgainCancelsTheFirstReply() async throws {
        let (first, firstFeed) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let (second, secondFeed) = AsyncThrowingStream<ChatEvent, Error>.makeStream()
        let streams = Streams([first, second])
        let reply = LiveReply(stream: { _ in streams.next() })
        reply.start(Chat(messages: [.user("One")], model: "m"))
        reply.start(Chat(messages: [.user("Two")], model: "m"))
        firstFeed.yield(.text("old"))
        firstFeed.finish()
        secondFeed.yield(.text("new"))
        try await settle { reply.parts == [.output("new")] }
        #expect(reply.isRunning, "the first reply ending doesn't end the second")
        secondFeed.finish()
        try await settle { !reply.isRunning }
        #expect(reply.parts == [.output("new")])
    }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(condition())
    }
}

private final class Streams: @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [AsyncThrowingStream<ChatEvent, Error>]

    init(_ streams: [AsyncThrowingStream<ChatEvent, Error>]) { self.streams = streams }

    func next() -> AsyncThrowingStream<ChatEvent, Error> {
        lock.lock()
        defer { lock.unlock() }
        return streams.removeFirst()
    }
}
