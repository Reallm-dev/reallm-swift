import Foundation
import Testing
@testable import Reallm

/// What `Chat.stream()` makes of server-sent events from `/v1/chat/completions`,
/// served by a real HTTP server on 127.0.0.1. The entree token comes from a developer token.
struct StreamTests {
    @Test func streamYieldsEachPieceAndSkipsComments() async throws {
        let lo = delta("lo")
        let server = try await LocalHTTPServer(
            entree(),
            .events([
                ": OPENROUTER PROCESSING\n\n",
                delta("Hel"),
                // One event split across two pieces, and two events in one.
                String(lo.prefix(40)), String(lo.dropFirst(40)) + delta(" there"),
                "data: [DONE]\n\n",
            ])
        )

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(error == nil)
        #expect(pieces == ["Hel", "lo", " there"])
        let chat = try #require(server.requests.last)
        #expect(chat.method == "POST")
        #expect(chat.path == "/v1/chat/completions")
        #expect(chat.header("Reallm-Entree-Token") == "entree-1")
        let body = try #require(try JSONSerialization.jsonObject(with: chat.body) as? [String: Any])
        #expect(body["stream"] as? Bool == true)
    }

    @Test func providerErrorMidStreamIsReplyFailedAfterTheText() async throws {
        let server = try await LocalHTTPServer(entree(), .events([delta("Hel"), openRouterMidStreamError]))

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces == ["Hel"])
        #expect(error as? ReallmError == .replyFailed(code: "502", message: "Provider disconnected unexpectedly"))
    }

    @Test func aSafeguardsBlockMidStreamIsBlockedAfterTheText() async throws {
        let blocked = #"data: {"error":{"code":"safeguard_blocked","message":"The reply was stopped by the project's safeguards"}}"# + "\n\n"
        let server = try await LocalHTTPServer(entree(), .events([delta("Hel"), blocked]))

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces == ["Hel"])
        #expect(error as? ReallmError == .blocked)
    }

    @Test func aProvidersContentFilterMidStreamIsBlockedAfterTheText() async throws {
        let filtered = #"data: {"id":"gen-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"content_filter"}]}"# + "\n\n"
        let server = try await LocalHTTPServer(entree(), .events([delta("Hel"), filtered, "data: [DONE]\n\n"]))

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces == ["Hel"])
        #expect(error as? ReallmError == .blocked)
    }

    @Test func relayInterruptionIsReplyFailedWithStreamInterrupted() async throws {
        let server = try await LocalHTTPServer(entree(), .events([delta("Hel"), relayInterrupted]))

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces == ["Hel"])
        #expect(error as? ReallmError == .replyFailed(
            code: "stream_interrupted", message: "The provider's stream ended before the reply finished"
        ))
    }

    @Test func rejectionBeforeTheStreamKeepsStatusCodeAndMessage() async throws {
        let server = try await LocalHTTPServer(
            entree(),
            .json(status: 429, #"{"error":{"code":429,"message":"Rate limit exceeded"}}"#)
        )

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces.isEmpty)
        #expect(error as? ReallmError == .rejected(status: 429, code: "429", message: "Rate limit exceeded"))
    }

    @Test func tooManySimultaneousRequestsBeforeTheStreamHasItsOwnCase() async throws {
        let server = try await LocalHTTPServer(
            entree(),
            .json(status: 429, #"{"error":"too_many_simultaneous_requests","detail":"This account allows 25 simultaneous requests, and that many are in progress. Try again when one finishes","limit":25,"retry_after":1}"#)
        )

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces.isEmpty)
        #expect(error as? ReallmError == .tooManySimultaneousRequests(limit: 25, retryAfter: 1))
    }

    @Test func streamCutOffBeforeDoneIsStreamInterruptedAfterTheText() async throws {
        let server = try await LocalHTTPServer(entree(), .events([delta("Hel")], drop: true))

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces == ["Hel"])
        #expect(error as? ReallmError == .replyFailed(
            code: "stream_interrupted", message: "The stream ended before the reply finished"
        ))
    }

    @Test func streamThatEndsWithoutDoneIsStreamInterrupted() async throws {
        let server = try await LocalHTTPServer(entree(), .events([delta("Hel"), delta("lo")]))

        let (pieces, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(pieces == ["Hel", "lo"])
        #expect(error as? ReallmError == .replyFailed(
            code: "stream_interrupted", message: "The stream ended before the reply finished"
        ))
    }

    @Test func streamSendsTheReallmObject() async throws {
        let server = try await LocalHTTPServer(entree(), .events([delta("Hi"), "data: [DONE]\n\n"]))

        let chat = Chat(messages: [.user("Hi")], model: "m", provider: "openrouter", openRouter: .init(sort: .latency))
        let (_, error) = await collect(chat, from: server)

        #expect(error == nil)
        let request = try #require(server.requests.last)
        let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let reallm = try #require(body["reallm"] as? [String: Any])
        #expect(reallm["provider"] as? String == "openrouter")
        #expect((reallm["openrouter"] as? [String: Any])?["sort"] as? String == "latency")
        #expect(body["stream"] as? Bool == true)
    }

    @Test func errorEventSplitAcrossReadsIsFound() async throws {
        let stream = delta("Hel") + openRouterMidStreamError
        let pieces = stride(from: 0, to: stream.utf8.count, by: 17).map { cut in
            String(decoding: Data(stream.utf8).dropFirst(cut).prefix(17), as: UTF8.self)
        }
        let server = try await LocalHTTPServer(entree(), .events(pieces))

        let (text, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(text == ["Hel"])
        #expect(error as? ReallmError == .replyFailed(code: "502", message: "Provider disconnected unexpectedly"))
    }

    @Test func textThatMentionsErrorIsNotAFailure() async throws {
        let server = try await LocalHTTPServer(entree(), .events([
            delta(#"{"error": "none"}"#), "data: {\"choices\":[],\"error\":null}\n\n", "data: [DONE]\n\n",
        ]))

        let (text, error) = await collect(Chat(messages: [.user("Hi")], model: "m"), from: server)

        #expect(error == nil)
        #expect(text == [#"{"error": "none"}"#])
    }
}

// MARK: - Fixtures

/// OpenRouter's mid-stream error, from its streaming docs: HTTP 200, then this event.
private let openRouterMidStreamError = """
    data: {"id":"gen-1","object":"chat.completion.chunk","created":1,"model":"m","provider":"OpenAI",\
    "error":{"code":502,"message":"Provider disconnected unexpectedly"},\
    "choices":[{"index":0,"delta":{"content":""},"finish_reason":"error"}]}\n\n
    """

/// What `inference/relays/openrouter.py` sends when the provider's stream breaks before any
/// chunk named itself: no id, created, or model.
private let relayInterrupted = """
    data: {"object": "chat.completion.chunk", "error": {"code": "stream_interrupted", \
    "message": "The provider's stream ended before the reply finished"}, \
    "choices": [{"index": 0, "delta": {"content": ""}, "finish_reason": "error"}]}\n\n
    """

private func entree() -> LocalHTTPServer.Reply {
    let stamp = serverExpiry(Date().addingTimeInterval(60))
    return .json(status: 200, #"{"entree_token":"entree-1","expires_at":"\#(stamp)"}"#)
}

private func delta(_ content: String) -> String {
    let chunk: [String: Any] = [
        "id": "gen-1", "object": "chat.completion.chunk", "created": 1, "model": "m",
        "choices": [["index": 0, "delta": ["content": content], "finish_reason": NSNull()]],
    ]
    let json = String(decoding: try! JSONSerialization.data(withJSONObject: chunk, options: .sortedKeys), as: UTF8.self)
    return "data: \(json)\n\n"
}

private func collect(_ chat: Chat, from server: LocalHTTPServer) async -> (pieces: [String], error: Error?) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    let core = ReallmCore(
        appKey: "proj-key",
        baseURL: server.baseURL,
        session: URLSession(configuration: configuration),
        appAttest: FakeAppAttest(isSupported: false),
        keyStore: MemoryKeyStore(),
        developerToken: "dev-token"
    )
    var pieces: [String] = []
    do {
        for try await piece in Bridge.shared.stream(chat, core: .success(core)).text {
            pieces.append(piece)
        }
        return (pieces, nil)
    } catch {
        return (pieces, error)
    }
}

/// A streamed tool loop: events in order, native content kept, and nothing kept from a
/// stream that fails.
struct StreamedToolLoopTests {
    static let native = #"{"provider":"p-1","model":"claude-opus-5-5","format":"anthropic","content":[{"type":"thinking","thinking":"","signature":"sig"}]}"#

    @Test func eventsArriveInOrderAndNativeContentGoesBack() async throws {
        let server = try await LocalHTTPServer(
            entree(),
            .events([
                chunk(#"{"reasoning_content":"Rain? "}"#),
                chunk(#"{"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"echo","arguments":""}}]}"#),
                chunk(#"{"tool_calls":[{"index":0,"function":{"arguments":"{\"text\":"}}]}"#),
                chunk(#"{"tool_calls":[{"index":0,"function":{"arguments":"\"wet\"}"}}]}"#),
                chunk(#"{"reallm":\#(Self.native)}"#),
                chunk("{}", finish: "tool_calls"),
                "data: [DONE]\n\n",
            ]),
            .events([chunk(#"{"content":"Coat."}"#), chunk("{}", finish: "stop"), "data: [DONE]\n\n"])
        )
        var events: [String] = []
        var finished: ChatResponse?
        for try await event in Bridge.shared.stream(chat(), core: .success(core(server))) {
            switch event {
            case .thinking(let text): events.append("thinking \(text)")
            case .text(let text): events.append("text \(text)")
            case .toolStarted(let call): events.append("started \(call.name) \(call.arguments)")
            case .toolFinished(let call): events.append("finished \(call.name) \(call.outcome == .output(ToolOutput("wet")))")
            case .roundFinished(let messages): events.append("round \(messages.count)")
            case .done(let response): finished = response
            }
        }
        #expect(events == ["thinking Rain? ", #"started echo {"text":"wet"}"#, "finished echo true", "round 2", "text Coat."])
        #expect(finished?.output == "Coat.")
        #expect(finished?.messages.map(\.role) == [.assistant, .tool, .assistant])

        let second = try JSONValue(parsing: try #require(server.requests.last).body)
        let assistant = try #require(second["messages"]?.array?[1])
        #expect(assistant["reallm"] == (try JSONValue(parsing: Data(Self.native.utf8))))
    }

    @Test func aStreamThatFailsAfterItsNativeContentLeavesNoMessage() async throws {
        let server = try await LocalHTTPServer(
            entree(),
            .events([chunk(#"{"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"echo","arguments":"{\"text\":\"x\"}"}}]}"#),
                     "data: [DONE]\n\n"]),
            .events([chunk(#"{"content":"Co"}"#), chunk(#"{"reallm":\#(Self.native)}"#), relayInterrupted])
        )
        do {
            for try await _ in Bridge.shared.stream(chat(), core: .success(core(server))) {}
            Issue.record("expected a failure")
        } catch let interrupted as ChatInterrupted {
            #expect(interrupted.messages.map(\.role) == [.assistant, .tool])
            #expect(interrupted.underlying as? ReallmError == .replyFailed(
                code: "stream_interrupted", message: "The provider's stream ended before the reply finished"
            ))
        }
    }

    @Test func textWithALineSeparatorIsKeptWhole() async throws {
        let server = try await LocalHTTPServer(entree(), .events([
            chunk(#"{"content":"a\#u{2028}b"}"#), chunk("{}", finish: "stop"), "data: [DONE]\n\n",
        ]))
        var text = ""
        for try await piece in Bridge.shared.stream(Chat(messages: [.user("Hi")], model: "m"), core: .success(core(server))).text {
            text += piece
        }
        #expect(text == "a\u{2028}b")
    }

    @Test func anEventThatDoesntReadIsAFailureNotASkip() async throws {
        let server = try await LocalHTTPServer(entree(), .events([
            chunk(#"{"content":"Hi"}"#), "data: {\"choices\": [\n\n", "data: [DONE]\n\n",
        ]))
        await #expect(throws: ReallmError.invalidResponse) {
            for try await _ in Bridge.shared.stream(Chat(messages: [.user("Hi")], model: "m"), core: .success(core(server))) {}
        }
    }

    @Test func parallelCallsWithoutAnIndexStaySeparate() async throws {
        let server = try await LocalHTTPServer(
            entree(),
            .events([
                chunk(#"{"tool_calls":[{"id":"a","type":"function","function":{"name":"echo","arguments":"{\"text\":\"1\"}"}}]}"#),
                chunk(#"{"tool_calls":[{"id":"b","type":"function","function":{"name":"echo","arguments":"{\"text\":\"2\"}"}}]}"#),
                chunk("{}", finish: "tool_calls"), "data: [DONE]\n\n",
            ]),
            .events([chunk(#"{"content":"Done."}"#), chunk("{}", finish: "stop"), "data: [DONE]\n\n"])
        )
        var finished: ChatResponse?
        for try await event in Bridge.shared.stream(chat(), core: .success(core(server))) {
            if case .done(let reply) = event { finished = reply }
        }
        #expect(finished?.toolCalls.map(\.outcome) == [.output(ToolOutput("1")), .output(ToolOutput("2"))])
    }

    private func chat() -> Chat {
        Chat(messages: [.user("Wear?")], model: "m", tools: [echo])
    }

    private func core(_ server: LocalHTTPServer) -> ReallmCore {
        ReallmCore(
            appKey: "proj-key", baseURL: server.baseURL, session: URLSession(configuration: .ephemeral),
            appAttest: FakeAppAttest(isSupported: false), keyStore: MemoryKeyStore(), developerToken: "dev-token"
        )
    }
}

private func chunk(_ delta: String, finish: String? = nil) -> String {
    let reason = finish.map { #""\#($0)""# } ?? "null"
    return #"data: {"id":"gen","object":"chat.completion.chunk","choices":[{"index":0,"delta":\#(delta),"finish_reason":\#(reason)}]}"# + "\n\n"
}
