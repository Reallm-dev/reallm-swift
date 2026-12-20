import Foundation
import Testing
@testable import Reallm

/// What `Chat` sends to `/v1/chat/completions`, and what it makes of the reply.
/// The entree token comes from a developer token, so each chat is two scripted exchanges.
extension ScriptedHTTPTests {
    struct ChatTests {
        @Test func chatSendsTheEntreeTokenAndReturnsOutputAndUsage() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Hello there"))

            let reply = try await Bridge.shared.invoke(
                Chat(messages: [.system("Be brief."), .user("Hi")], model: "openai/gpt-4o-mini", temperature: 0.2),
                core: makeCore()
            )

            #expect(reply.output == "Hello there")
            #expect(reply.usage.inputTokens == 3)
            #expect(reply.usage.outputTokens == 5)
            let chat = try #require(ScriptedHTTP.recorded().last)
            #expect(chat.method == "POST")
            #expect(chat.url == "http://127.0.0.1:8000/v1/chat/completions")
            #expect(chat.header("Reallm-Entree-Token") == "entree-1")
            #expect(chat.header("Authorization") == nil)
            let body = try object(chat.body)
            #expect(body["model"] as? String == "openai/gpt-4o-mini")
            #expect(body["temperature"] as? Double == 0.2)
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.map { $0["role"] as? String } == ["system", "user"])
            #expect(messages[1]["content"] as? String == "Hi")
        }

        @Test func rejectedChatSurfacesTheServerCode() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 403, #"{"error":"no_provider_configured"}"#)
            )

            await #expect(throws: ReallmError.rejected(status: 403, code: "no_provider_configured", message: nil)) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func aSafeguardsBlockSaysOnlyBlocked() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 422, #"{"error":"safeguard_blocked","detail":"The reply was stopped by the project's safeguards"}"#)
            )

            await #expect(throws: ReallmError.blocked) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func aProvidersContentFilterIsBlocked() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                completionJSON(content: "I can't help with", finish: "content_filter")
            )

            await #expect(throws: ReallmError.blocked) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func aCharacterLimitSaysTheLimit() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 400, #"{"error":"too_long","detail":"The input name is longer than 5 characters","max_chars":5,"input":"name"}"#),
                entreeJSON(token: "entree-2", lifetime: 60),
                .json(status: 400, #"{"error":"too_long","detail":"A message is longer than 3 characters","max_chars":3}"#)
            )

            await #expect(throws: ReallmError.tooLong(maxCharacters: 5, input: "name")) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
            await #expect(throws: ReallmError.tooLong(maxCharacters: 3, input: nil)) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func tooManySimultaneousRequestsSaysTheLimitAndWhenToTryAgain() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 429, #"{"error":"too_many_simultaneous_requests","detail":"This account allows 10 simultaneous requests, and that many are in progress. Try again when one finishes","limit":10,"retry_after":1}"#)
            )

            await #expect(throws: ReallmError.tooManySimultaneousRequests(limit: 10, retryAfter: 1)) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
            #expect(ReallmError.tooManySimultaneousRequests(limit: 10, retryAfter: 1).localizedDescription
                == "This app's account allows 10 simultaneous requests, and that many are in progress. Try again in 1 second.")
            // A limit of 0 means chat is off for the account: no "try again".
            #expect(ReallmError.tooManySimultaneousRequests(limit: 0, retryAfter: 1).localizedDescription
                == "This app's account can't make chat requests at the moment.")
            // A provider's own 429 stays a rejection.
            #expect(ReallmError.rejected(status: 429, body: Data(#"{"error":{"code":429,"message":"Rate limit exceeded"}}"#.utf8))
                == .rejected(status: 429, code: "429", message: "Rate limit exceeded"))
        }

        @Test func monthlyRequestsUsedUpSaysTheNumberAndWhenTheyStartAgain() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 429, #"{"error":"monthly_requests_used_up","detail":"This account has used its 10,000 requests for November. They start again on 1 December, or right away on a bigger plan","limit":10000,"resets_at":"2026-12-01T00:00:00Z"}"#)
            )
            let resetsAt = try #require(ISO8601.date(from: "2026-12-01T00:00:00Z"))

            await #expect(throws: ReallmError.monthlyRequestsUsedUp(limit: 10000, resetsAt: resetsAt)) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
            #expect(ReallmError.monthlyRequestsUsedUp(limit: 10000, resetsAt: nil).localizedDescription
                == "This app's account has used its \(10000.formatted()) requests for this month.")
            // Without the number, it stays a plain rejection.
            #expect(ReallmError.rejected(status: 429, body: Data(#"{"error":"monthly_requests_used_up"}"#.utf8))
                == .rejected(status: 429, code: "monthly_requests_used_up", message: nil))
        }

        @Test func failedStatusIsAnErrorEvenWhenTheBodyLooksLikeAReply() async throws {
            ScriptedHTTP.reset()
            let reply = completionJSON(content: "not really")
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                ScriptedHTTP.Exchange(status: 502, body: reply.body, failure: false)
            )

            await #expect(throws: ReallmError.rejected(status: 502, code: nil, message: nil)) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func providerErrorKeepsItsCodeAndMessage() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 401, #"{"error":{"message":"No auth credentials found","code":401}}"#)
            )

            await #expect(throws: ReallmError.rejected(status: 401, code: "401", message: "No auth credentials found")) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func providerFailureInsideAnAcceptedReplyIsReplyFailed() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 200, """
                    {"id":"gen-1","object":"chat.completion","created":1,"model":"m","choices":[{"index":0,\
                    "message":{"role":"assistant","content":""},"finish_reason":"error",\
                    "error":{"code":502,"message":"Provider returned error"}}]}
                    """)
            )

            await #expect(throws: ReallmError.replyFailed(code: "502", message: "Provider returned error")) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        @Test func entreeRejectionStopsBeforeChat() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                .json(status: 403, #"{"error":"invalid_developer_token","detail":"Developer token invalid or not valid for this app"}"#)
            )

            await #expect(
                throws: ReallmError.rejected(
                    status: 403,
                    code: "invalid_developer_token",
                    message: "Developer token invalid or not valid for this app"
                )
            ) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
            #expect(ScriptedHTTP.recorded().count == 1)
        }

        @Test func baseURLEndingInV1IsNotDoubled() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "ok"))

            _ = try await Bridge.shared.invoke(
                Chat(messages: [.user("Hi")], model: "m"),
                core: makeCore(baseURL: "http://127.0.0.1:8000/v1/")
            )

            #expect(ScriptedHTTP.recorded().map(\.url) == [
                "http://127.0.0.1:8000/v1/keychain/entree",
                "http://127.0.0.1:8000/v1/chat/completions",
            ])
        }

        // MARK: - Structured output

        @Test func structuredOutputSendsAStrictJSONSchemaAndDecodesTheReply() async throws {
            let reply: [String: Any] = [
                "city": "Kyiv",
                "sky": "rain",
                "hours": [["hour": 9, "celsius": 11.5], ["hour": 10, "celsius": 12]],
                "windy": true,
                "note": NSNull(),
                "issued": "2026-10-25T09:00:00Z",
            ]
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: try jsonText(reply)))

            let forecast = try await Bridge.shared.invokeStructured(
                Chat(messages: [.user("Weather in Kyiv?")], model: "m"), as: Forecast.self, core: makeCore()
            )

            #expect(forecast == Forecast(
                city: "Kyiv",
                sky: .rain,
                hours: [.init(hour: 9, celsius: 11.5), .init(hour: 10, celsius: 12)],
                windy: true,
                note: nil,
                issued: Date(timeIntervalSince1970: 1_792_918_800)
            ))

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            let format = try #require(body["response_format"] as? [String: Any])
            #expect(format["type"] as? String == "json_schema")
            let jsonSchema = try #require(format["json_schema"] as? [String: Any])
            #expect(jsonSchema["name"] as? String == "output")
            #expect(jsonSchema["strict"] as? Bool == true)
            let schema = try #require(jsonSchema["schema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            #expect(schema["additionalProperties"] as? Bool == false)
            #expect(Set(schema["required"] as? [String] ?? []) == ["city", "sky", "hours", "windy", "note", "issued"])
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            #expect(properties["city"]?["type"] as? String == "string")
            #expect(properties["sky"]?["enum"] as? [String] == ["clear", "cloudy", "rain"])
            #expect(properties["windy"]?["type"] as? String == "boolean")
            #expect(properties["note"]?["type"] as? [String] == ["string", "null"])
            #expect(properties["issued"]?["type"] as? String == "string")
            #expect(properties["issued"]?["format"] as? String == "date-time")
            let hours = try #require(properties["hours"])
            #expect(hours["type"] as? String == "array")
            let hour = try #require(hours["items"] as? [String: Any])
            let hourProperties = try #require(hour["properties"] as? [String: [String: Any]])
            #expect(hourProperties["hour"]?["type"] as? String == "integer")
            #expect(hourProperties["celsius"]?["type"] as? String == "number")
        }

        @Test func structuredReplyThatDoesNotMatchIsADecodingError() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: #"{"city":"Kyiv"}"#))

            await #expect(throws: DecodingError.self) {
                try await Bridge.shared.invokeStructured(
                    Chat(messages: [.user("Weather?")], model: "m"), as: Forecast.self, core: makeCore()
                )
            }
        }

        // MARK: - Images

        @Test func imagesBecomeContentPartsWithTheirRealMediaType() async throws {
            let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
            let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00])
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Two cats"))

            _ = try await Bridge.shared.invoke(
                Chat(
                    messages: [.user("What is in these?", images: [
                        .url("https://example.com/cat.png"), .data(png), .data(jpeg),
                    ])],
                    model: "m"
                ),
                core: makeCore()
            )

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            let message = try #require((body["messages"] as? [[String: Any]])?.first)
            let parts = try #require(message["content"] as? [[String: Any]])
            #expect(parts.map { $0["type"] as? String } == ["text", "image_url", "image_url", "image_url"])
            #expect(parts[0]["text"] as? String == "What is in these?")
            let urls = parts.dropFirst().map { ($0["image_url"] as? [String: Any])?["url"] as? String }
            #expect(urls == [
                "https://example.com/cat.png",
                "data:image/png;base64,\(png.base64EncodedString())",
                "data:image/jpeg;base64,\(jpeg.base64EncodedString())",
            ])
        }

        // MARK: - Routing options

        @Test func invokeSendsTheReallmObject() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Hi"))

            _ = try await Bridge.shared.invoke(
                Chat(messages: [.user("Hi")], model: "alias-smart", effort: .high, provider: "anthropic", retries: 0),
                core: makeCore()
            )

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            let reallm = try #require(body["reallm"] as? [String: Any])
            #expect(reallm["provider"] as? String == "anthropic")
            #expect(reallm["retries"] as? Int == 0)
            #expect(reallm["effort"] as? String == "high")
            #expect(reallm["openrouter"] == nil)
            #expect(body["model"] as? String == "alias-smart")
            #expect(body["messages"] != nil)
        }

        @Test func structuredInvokeSendsTheReallmObject() async throws {
            ScriptedHTTP.reset()
            let forecast = try jsonText([
                "city": "Kyiv", "sky": "clear", "hours": [["hour": 9, "celsius": 12.5]],
                "windy": false, "note": NSNull(), "issued": "1970-01-01T00:00:00Z",
            ])
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: forecast))

            _ = try await Bridge.shared.invokeStructured(
                Chat(messages: [.user("Weather?")], model: "m", effort: .low), as: Forecast.self, core: makeCore()
            )

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            #expect((body["reallm"] as? [String: Any])?["effort"] as? String == "low")
            #expect(body["response_format"] != nil)
        }

        @Test func nothingSetSendsNoReallmObject() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Hi"))

            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            #expect(body["reallm"] == nil)
        }

        @Test func effortOffIsSentAsNone() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Hi"))

            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m", effort: .off), core: makeCore())

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            #expect((body["reallm"] as? [String: Any])?["effort"] as? String == "none")
        }

        @Test func openRouterOptionsUseOpenRoutersFieldNames() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Hi"))

            let options = OpenRouterOptions(
                order: ["anthropic"], only: ["anthropic", "google-vertex"], ignore: ["azure"],
                sort: .price, allowFallbacks: false, requireParameters: true,
                dataCollection: .deny, zdr: true, quantizations: ["fp8"],
                maxPrice: .init(prompt: 1, completion: 2.5)
            )
            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m", openRouter: options), core: makeCore())

            let body = try object(try #require(ScriptedHTTP.recorded().last).body)
            let openRouter = try #require((body["reallm"] as? [String: Any])?["openrouter"] as? [String: Any])
            #expect(openRouter["order"] as? [String] == ["anthropic"])
            #expect(openRouter["only"] as? [String] == ["anthropic", "google-vertex"])
            #expect(openRouter["ignore"] as? [String] == ["azure"])
            #expect(openRouter["sort"] as? String == "price")
            #expect(openRouter["allow_fallbacks"] as? Bool == false)
            #expect(openRouter["require_parameters"] as? Bool == true)
            #expect(openRouter["data_collection"] as? String == "deny")
            #expect(openRouter["zdr"] as? Bool == true)
            #expect(openRouter["quantizations"] as? [String] == ["fp8"])
            let maxPrice = try #require(openRouter["max_price"] as? [String: Any])
            #expect(maxPrice["prompt"] as? Double == 1)
            #expect(maxPrice["completion"] as? Double == 2.5)
            #expect(maxPrice["request"] == nil)
        }

        @Test func chatRequestsWaitLongerThanTheServersDeadline() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), completionJSON(content: "Hi"))

            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())

            #expect(try #require(ScriptedHTTP.recorded().last).timeout >= 660)
        }

        @Test func newServerErrorsArriveAsRejected() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 404, #"{"error":"model_unavailable","detail":"No enabled provider offers m"}"#)
            )

            await #expect(throws: ReallmError.rejected(status: 404, code: "model_unavailable", message: "No enabled provider offers m")) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: makeCore())
            }
        }

        // MARK: - Helpers

        private func makeCore(baseURL: String = "http://127.0.0.1:8000") -> ReallmCore {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScriptedHTTP.self]
            configuration.urlCache = nil
            return ReallmCore(
                appKey: "proj-key",
                baseURL: URL(string: baseURL)!,
                session: URLSession(configuration: configuration),
                appAttest: FakeAppAttest(isSupported: false),
                keyStore: MemoryKeyStore(),
                developerToken: "dev-token"
            )
        }
    }
}

@Structured
private struct Forecast: Equatable {
    @Structured
    enum Sky: String {
        case clear, cloudy, rain
    }

    @Structured
    struct Hour: Equatable {
        let hour: Int
        let celsius: Double
    }

    let city: String
    let sky: Sky
    let hours: [Hour]
    let windy: Bool
    let note: String?
    let issued: Date
}

private func completionJSON(content: String, finish: String = "stop") -> ScriptedHTTP.Exchange {
    let body: [String: Any] = [
        "id": "chatcmpl-1",
        "object": "chat.completion",
        "created": 1,
        "model": "m",
        "choices": [["index": 0, "message": ["role": "assistant", "content": content], "finish_reason": finish]],
        "usage": ["prompt_tokens": 3, "completion_tokens": 5, "total_tokens": 8],
    ]
    return .json(status: 200, (try? jsonText(body)) ?? "{}")
}

private func jsonText(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

private func object(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}
