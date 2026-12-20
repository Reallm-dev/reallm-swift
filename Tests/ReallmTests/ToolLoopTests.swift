import Foundation
import Testing
@testable import Reallm

/// The tool loop, over scripted HTTP: rounds, results, history, and failures.
extension ScriptedHTTPTests {
    struct ToolLoopTests {
        static let native: JSONValue = .object([
            "provider": .string("p-1"), "model": .string("claude-opus-5-5"), "format": .string("anthropic"),
            "content": .array([.object(["type": .string("thinking"), "thinking": .string(""), "signature": .string("sig")])]),
        ])

        @Test func parallelCallsRunAndTheirResultsGoBackInCallOrder() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "slow", #"{"seconds":0.05}"#), ("b", "echo", #"{"text":"hi"}"#)], native: Self.native),
                reply(text: "Done.")
            )
            let response = try await Bridge.shared.invoke(chat(tools: [slow, echo]), core: makeCore())

            #expect(response.output == "Done.")
            #expect(response.toolCalls.map(\.name) == ["slow", "echo"])
            #expect(response.toolCalls.map(\.outcome) == [.output(ToolOutput("slept")), .output(ToolOutput("hi"))])
            #expect(response.messages.map(\.role) == [.assistant, .tool, .tool, .assistant])
            #expect(response.usage == .init(inputTokens: 6, outputTokens: 10))

            let second = try body(ScriptedHTTP.recorded()[2])
            let sent = try #require(second["messages"]?.array)
            #expect(sent.map { $0["role"]?.string } == ["user", "assistant", "tool", "tool"])
            #expect(sent[1]["reallm"] == Self.native)
            #expect(sent[2]["tool_call_id"] == .string("a"))
            #expect(sent[3]["content"] == .string("hi"))
        }

        @Test func toolsAndHistoryAreIdenticalAcrossRounds() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "echo", #"{"text":"x"}"#)], native: Self.native),
                reply(toolCalls: [("b", "echo", #"{"text":"y"}"#)]),
                reply(text: "Done.")
            )
            _ = try await Bridge.shared.invoke(chat(tools: [echo, slow]), core: makeCore())

            let bodies = try ScriptedHTTP.recorded().dropFirst().map(body)
            let tools = bodies.map { $0["tools"] }
            #expect(tools[0] == tools[1] && tools[1] == tools[2])
            let first = try #require(bodies[1]["messages"]?.array)
            let second = try #require(bodies[2]["messages"]?.array)
            #expect(Array(second.prefix(first.count)) == first)
            // Byte for byte, keys sorted: the server converts these the same way every round.
            let raw = ScriptedHTTP.recorded().dropFirst().map { String(decoding: $0.body, as: UTF8.self) }
            let sortedEverywhere = raw.allSatisfy { $0.contains(#""function":{"description":"#) }
            #expect(sortedEverywhere)
        }

        @Test func aThrownErrorOrUnknownToolBecomesAnErrorResultAndTheLoopGoesOn() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "broken", "{}"), ("b", "missing", "{}"), ("c", "echo", #"{"wrong":1}"#)]),
                reply(text: "Sorry.")
            )
            let response = try await Bridge.shared.invoke(chat(tools: [broken, echo]), core: makeCore())

            #expect(response.toolCalls.map(\.outcome) == [
                .failed("The weather service is down."),
                .failed("There is no tool called missing."),
                response.toolCalls[2].outcome,
            ])
            if case .failed(let message)? = response.toolCalls[2].outcome {
                #expect(message.hasPrefix("The arguments didn't match"))
            } else {
                Issue.record("a decoding failure should be a failed call")
            }
            let results = response.messages.filter { $0.role == .tool }
            let allFailed = results.allSatisfy { $0.isError }
            #expect(allFailed)
            #expect(results[0].text == "Error: The weather service is down.")
        }

        @Test func aToolsOwnCancellationIsAFailedResultNotTheEndOfTheChat() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "quits", "{}"), ("b", "echo", #"{"text":"x"}"#)]),
                reply(text: "Done.")
            )
            let response = try await Bridge.shared.invoke(chat(tools: [quits, echo]), core: makeCore())
            #expect(response.output == "Done.")
            #expect(response.toolCalls[1].outcome == .output(ToolOutput("x")))
            if case .failed? = response.toolCalls[0].outcome {} else { Issue.record("expected a failed call") }
        }

        @Test func aStructuredAnswerIsTheFinalTurnsText() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(text: "Let me check.", toolCalls: [("a", "echo", #"{"text":"x"}"#)]),
                reply(text: #"{"word":"coat"}"#)
            )
            #expect(try await Bridge.shared.invokeStructured(chat(tools: [echo]), as: Word.self, core: makeCore()) == Word(word: "coat"))
        }

        @Test func theRoundLimitStopsALoopThatNeverEnds() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "echo", #"{"text":"1"}"#)]),
                reply(toolCalls: [("b", "echo", #"{"text":"2"}"#)])
            )
            var chat = chat(tools: [echo])
            chat.maxToolRounds = 1
            do {
                _ = try await Bridge.shared.invoke(chat, core: makeCore())
                Issue.record("expected the round limit")
            } catch let interrupted as ChatInterrupted {
                #expect(interrupted.underlying as? ReallmError == .toolRoundsExceeded(limit: 1))
                // The last calls get results too, so the history can be sent again.
                #expect(interrupted.messages.map(\.role) == [.assistant, .tool, .assistant, .tool])
                #expect(interrupted.messages[3].isError)
            }
        }

        @Test func aFailureAfterAToolRanKeepsTheMessagesSoFar() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "echo", #"{"text":"sent"}"#)], native: Self.native),
                .json(status: 502, #"{"error":"provider_unreachable","detail":"Could not reach the provider"}"#)
            )
            do {
                _ = try await Bridge.shared.invoke(chat(tools: [echo]), core: makeCore())
                Issue.record("expected a failure")
            } catch let interrupted as ChatInterrupted {
                #expect(interrupted.messages.map(\.role) == [.assistant, .tool])
                #expect(interrupted.messages[0].native == Self.native)
                #expect(interrupted.underlying as? ReallmError == .rejected(
                    status: 502, code: "provider_unreachable", message: "Could not reach the provider"
                ))
            }
        }

        @Test func aFailureBeforeAnyToolRanIsThrownAsIs() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), .json(status: 403, #"{"error":"no_provider_configured"}"#))
            await #expect(throws: ReallmError.rejected(status: 403, code: "no_provider_configured", message: nil)) {
                try await Bridge.shared.invoke(chat(tools: [echo]), core: makeCore())
            }
        }

        @Test func toolChoiceGoesInTheFirstRoundOnly() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "echo", #"{"text":"x"}"#)]),
                reply(text: "Done.")
            )
            var chat = chat(tools: [echo])
            chat.toolChoice = .tool(echo)
            _ = try await Bridge.shared.invoke(chat, core: makeCore())

            let bodies = try ScriptedHTTP.recorded().dropFirst().map(body)
            #expect(bodies[0]["tool_choice"]?["function"]?["name"] == .string("echo"))
            #expect(bodies[1]["tool_choice"] == .string("auto"))
        }

        @Test func structuredRepliesCanUseToolsFirst() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                reply(toolCalls: [("a", "echo", #"{"text":"x"}"#)]),
                reply(text: #"{"word":"umbrella"}"#)
            )
            let answer = try await Bridge.shared.invokeStructured(chat(tools: [echo]), as: Word.self, core: makeCore())
            #expect(answer == Word(word: "umbrella"))
            let bodies = try ScriptedHTTP.recorded().dropFirst().map(body)
            #expect(bodies[0]["response_format"] == bodies[1]["response_format"])
            #expect(bodies[0]["response_format"] != nil)
        }

        // MARK: - Helpers

        private func chat(tools: [Tool]) -> Chat {
            Chat(messages: [.user("What should I wear?")], model: "alias-smart", tools: tools)
        }

        private func makeCore() -> ReallmCore {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScriptedHTTP.self]
            configuration.urlCache = nil
            return ReallmCore(
                appKey: "proj-key", baseURL: URL(string: "http://127.0.0.1:8000")!,
                session: URLSession(configuration: configuration),
                appAttest: FakeAppAttest(isSupported: false), keyStore: MemoryKeyStore(), developerToken: "dev-token"
            )
        }
    }
}

@Structured
struct Word: Equatable {
    let word: String
}

private struct EchoArguments: Decodable { let text: String }
private struct SlowArguments: Decodable { let seconds: Double }

let echo = Tool(name: "echo", description: "Repeats text", parameters: [
    "type": "object", "properties": ["text": ["type": "string"]], "required": ["text"],
]) { arguments in
    ToolOutput(try JSONDecoder().decode(EchoArguments.self, from: arguments).text)
}

let slow = Tool(name: "slow", description: "Waits", parameters: ["type": "object"]) { arguments in
    let seconds = try JSONDecoder().decode(SlowArguments.self, from: arguments).seconds
    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    return ToolOutput("slept")
}

private struct Outage: LocalizedError {
    var errorDescription: String? { "The weather service is down." }
}

let broken = Tool(name: "broken", description: "Fails", parameters: ["type": "object"]) { _ in throw Outage() }

let quits = Tool(name: "quits", description: "Gives up", parameters: ["type": "object"]) { _ in throw CancellationError() }

func reply(text: String = "", toolCalls: [(String, String, String)] = [], native: JSONValue? = nil) -> ScriptedHTTP.Exchange {
    var message: [String: JSONValue] = ["role": .string("assistant"), "content": text.isEmpty ? .null : .string(text)]
    if !toolCalls.isEmpty {
        message["tool_calls"] = .array(toolCalls.map { id, name, arguments in
            .object(["id": .string(id), "type": .string("function"),
                     "function": .object(["name": .string(name), "arguments": .string(arguments)])])
        })
    }
    if let native { message["reallm"] = native }
    let body: JSONValue = .object([
        "id": .string("gen"), "object": .string("chat.completion"),
        "choices": .array([.object(["index": .number(0), "message": .object(message),
                                    "finish_reason": .string(toolCalls.isEmpty ? "stop" : "tool_calls")])]),
        "usage": .object(["prompt_tokens": .number(3), "completion_tokens": .number(5)]),
    ])
    return .json(status: 200, String(decoding: try! body.data(), as: UTF8.self))
}

func body(_ record: ScriptedHTTP.Record) throws -> JSONValue {
    try JSONValue(parsing: record.body)
}

// MARK: - A real @Tool, end to end

@Structured
enum TempUnit: String {
    case celsius, fahrenheit
}

/// Current weather for a city.
/// - Parameters:
///   - city: The city to look up.
///   - unit: Celsius or Fahrenheit.
@Tool
func getWeather(city: String, unit: TempUnit = .celsius) async throws -> String {
    "Rain, 9 \(unit == .celsius ? "°C" : "°F") in \(city)"
}

extension ScriptedHTTPTests.ToolLoopTests {
    @Test func aToolMarkedWithTheMacroRunsInTheLoop() async throws {
        ScriptedHTTP.reset()
        ScriptedHTTP.enqueue(
            entreeJSON(token: "entree-1", lifetime: 60),
            reply(toolCalls: [("a", "getWeather", #"{"city":"Kyiv","unit":null}"#)]),
            reply(text: "Take a coat.")
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedHTTP.self]
        let core = ReallmCore(
            appKey: "proj-key", baseURL: URL(string: "http://127.0.0.1:8000")!,
            session: URLSession(configuration: configuration),
            appAttest: FakeAppAttest(isSupported: false), keyStore: MemoryKeyStore(), developerToken: "dev-token"
        )
        let response = try await Bridge.shared.invoke(
            Chat(messages: [.user("Wear?")], model: "m", tools: [$getWeather]), core: core
        )
        #expect(response.toolCalls.first?.outcome == .output(ToolOutput("Rain, 9 °C in Kyiv")))

        let first = try body(ScriptedHTTP.recorded()[1])
        let function = try #require(first["tools"]?.array?.first?["function"])
        #expect(function["name"] == .string("getWeather"))
        #expect(function["description"] == .string("Current weather for a city."))
        #expect(function["strict"] == .bool(true))
        let parameters = try #require(function["parameters"])
        #expect(parameters["required"] == .array([.string("city"), .string("unit")]))
        #expect(parameters["additionalProperties"] == .bool(false))
        #expect(parameters["properties"]?["city"] == .object(["type": .string("string"), "description": .string("The city to look up.")]))
        #expect(parameters["properties"]?["unit"]?["anyOf"]?.array?.first == .object([
            "type": .string("string"), "enum": .array([.string("celsius"), .string("fahrenheit")]),
        ]))
    }
}


// MARK: - Macros on everyday code: isolation the macro can't see, backticks, CodingKeys

@MainActor final class Counter {
    var count = 0
}

extension Counter {
    /// Adds one.
    @Tool func bump() -> Int {
        count += 1
        return count
    }
}

@Structured
struct Entry: Equatable {
    let `default`: String
    let firstName: String

    enum CodingKeys: String, CodingKey {
        case `default`
        case firstName = "first_name"
    }
}

/// Files an entry.
/// - Parameter default: The default value.
@Tool func file(`default`: String) -> String { "filed \(`default`)" }

@MainActor
struct MacroCompatibilityTests {
    @Test func aMainActorMethodInAnExtensionIsAToolThatRuns() async throws {
        let counter = Counter()
        let tool = counter.$bump
        let output = try await tool.call(Data("{}".utf8))
        #expect(output == ToolOutput("1"))
        #expect(counter.count == 1)
    }

    @Test func backtickedNamesAndCodingKeysMatchTheJSON() throws {
        let schema = try #require(JSONValue(any: Entry.jsonSchema))
        #expect(schema["required"] == .array([.string("default"), .string("first_name")]))
        let entry = try JSONDecoder().decode(Entry.self, from: Data(#"{"default":"x","first_name":"Ann"}"#.utf8))
        #expect(entry == Entry(default: "x", firstName: "Ann"))
    }

    @Test func aBacktickedParameterReadsItsPlainName() async throws {
        let output = try await $file.call(Data(#"{"default":"memo"}"#.utf8))
        #expect(output == ToolOutput("filed memo"))
        #expect($file.parameters["required"] == .array([.string("default")]))
    }
}
