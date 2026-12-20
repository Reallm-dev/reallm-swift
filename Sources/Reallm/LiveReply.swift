//
//  LiveReply.swift
//  Reallm
//

#if canImport(Observation)
import Foundation
import Observation

/// One reply that fills itself in as it streams, for a SwiftUI view to watch.
///
/// ```swift
/// @State private var reply = LiveReply()
///
/// var body: some View {
///     ForEach(Array(reply.parts.enumerated()), id: \.offset) { _, part in PartView(part) }
///     Button("Ask") { reply.start(chat) }
/// }
/// ```
///
/// Creating one does nothing, so it's safe as a `@State` value; `start` sends the chat.
@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
@MainActor @Observable
public final class LiveReply {
    /// What has happened so far, in order. A run of reasoning or text grows in place.
    public private(set) var parts: [ChatResponse.Part] = []
    /// What the reply has added to the conversation so far, kept when it fails or is
    /// cancelled: add these to your list.
    public private(set) var messages: [Message] = []
    /// The tools running right now.
    public private(set) var runningTools: [ToolCall] = []
    /// The finished reply.
    public private(set) var response: ChatResponse?
    /// Why the reply stopped early, if it did.
    public private(set) var error: (any Error)?
    public private(set) var isRunning = false

    /// Whether the reply was blocked (`ReallmError.blocked`): by the project's safeguards, or
    /// by Apple's guardrails. The text the blocked turn had shown is taken out of `parts`, so
    /// the view can put its own line in its place; earlier rounds' tools stay.
    public var isBlocked: Bool {
        let underlying = (error as? ChatInterrupted)?.underlying ?? error
        return underlying as? ReallmError == .blocked
    }

    /// The answer so far: the last run of text.
    public var output: String {
        for part in parts.reversed() {
            if case .output(let text) = part { return text }
        }
        return ""
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    /// Where the round now streaming begins in `parts`: what a block takes back.
    @ObservationIgnored private var roundStart = 0
    /// Which `start` is current; an older task's events are ignored.
    @ObservationIgnored private var run = 0
    @ObservationIgnored private let makeEvents: @Sendable (Chat) -> AsyncThrowingStream<ChatEvent, Error>

    public convenience init() {
        self.init(stream: { $0.stream() })
    }

    init(stream: @escaping @Sendable (Chat) -> AsyncThrowingStream<ChatEvent, Error>) {
        makeEvents = stream
    }

    /// Sends the chat, cancelling a reply that is still running.
    public func start(_ chat: Chat) {
        cancel()
        parts = []
        roundStart = 0
        messages = []
        runningTools = []
        response = nil
        error = nil
        isRunning = true
        let events = makeEvents(chat)
        run += 1
        let run = run
        task = Task { [weak self] in
            do {
                for try await event in events {
                    guard let self, self.run == run, !Task.isCancelled else { return }
                    self.apply(event)
                }
            } catch {
                guard let self, self.run == run, !Task.isCancelled else { return }
                self.error = error
                if let interrupted = error as? ChatInterrupted { self.messages = interrupted.messages }
                if self.isBlocked { self.parts.removeSubrange(min(self.roundStart, self.parts.count)...) }
            }
            // A reply that was replaced or cancelled leaves the state to its successor.
            guard let self, self.run == run, !Task.isCancelled else { return }
            self.finish()
        }
    }

    /// Stops the reply. What it added so far stays in `messages`.
    public func cancel() {
        task?.cancel()
        task = nil
        finish()
    }

    private func finish() {
        isRunning = false
        runningTools = []
    }

    private func apply(_ event: ChatEvent) {
        switch event {
        case .thinking(let piece):
            if case .reasoning(let text)? = parts.last {
                parts[parts.count - 1] = .reasoning(text + piece)
            } else {
                parts.append(.reasoning(piece))
            }
        case .text(let piece):
            if case .output(let text)? = parts.last {
                parts[parts.count - 1] = .output(text + piece)
            } else {
                parts.append(.output(piece))
            }
        case .toolStarted(let call):
            runningTools.append(call)
            parts.append(.toolCall(call))
        case .toolFinished(let call):
            runningTools.removeAll { $0.id == call.id }
            if let index = parts.lastIndex(where: { if case .toolCall(let known) = $0 { known.id == call.id } else { false } }) {
                parts[index] = .toolCall(call)
            }
        case .roundFinished(let added):
            messages = added
            roundStart = parts.count
        case .done(let reply):
            response = reply
            messages = reply.messages
        }
    }
}
#endif
