import Foundation
import Testing
@testable import Reallm

/// Conversations started from a Prompt: the prompt message, a chat without a model,
/// and the pinned version that comes back on replies.
struct PromptMessageTests {
    struct Reading: Encodable, Sendable {
        let name: String
        let card: String
        let first: Bool
    }

    @Test func aPromptMessageGoesOutInItsOwnShape() throws {
        let start = Message.prompt("tarot-reading", input: Reading(name: "Anna", card: "Death", first: true), version: 3)
        #expect(start.wire == .object([
            "role": .string("prompt"),
            "prompt": .string("tarot-reading"),
            "input": .object(["name": .string("Anna"), "card": .string("Death"), "first": .bool(true)]),
            "version": .number(3),
        ]))
        #expect(Message.prompt("tarot-reading").wire["input"] == .object([:]))
        #expect(Message.prompt("tarot-reading").wire["version"] == nil)
    }

    @Test func aPromptConversationSavesAndRestoresExactly() throws {
        let pinned = Message(role: .assistant, text: "Shuffling.",
                             native: .object(["prompt": .object(["slug": .string("tarot-reading"), "version": .number(4)])]))
        let conversation: [Message] = [.prompt("tarot-reading", input: ["name": "Anna"]), .user("Go"), pinned]
        let restored = try JSONDecoder().decode([Message].self, from: try JSONEncoder().encode(conversation))
        #expect(restored == conversation)
        #expect(restored[2].wire["reallm"] == pinned.native)
    }
}

extension ScriptedHTTPTests {
    struct PromptChatTests {
        @Test func aChatFromAPromptSendsNoModelAndReadsThePin() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 200, """
                    {"id":"c","object":"chat.completion","created":1,"model":"m","choices":[{"index":0,"message":\
                    {"role":"assistant","content":"The Tower.","reallm":{"prompt":{"slug":"tarot-reading","version":2}}},\
                    "finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":5}}
                    """)
            )

            var messages: [Message] = [.prompt("tarot-reading", input: ["name": "Anna"]), .user("Draw")]
            let reply = try await Bridge.shared.invoke(Chat(messages: messages), core: makeCore())

            #expect(reply.output == "The Tower.")
            #expect(reply.promptVersion == 2)
            let request = try #require(ScriptedHTTP.recorded().last)
            let body = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
            #expect(body["model"] == nil)
            let sent = try #require(body["messages"] as? [[String: Any]])
            #expect(sent[0]["role"] as? String == "prompt")
            #expect(sent[0]["prompt"] as? String == "tarot-reading")
            #expect((sent[0]["input"] as? [String: String]) == ["name": "Anna"])

            // The pin rides on the reply's messages, so the next turn sends it back.
            messages += reply.messages
            let next = try #require(messages.last?.wire["reallm"]?["prompt"])
            #expect(next["version"]?.int == 2)
        }

        @Test func aChatWithoutAModelOrAPromptFailsBeforeSendingIt() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60))
            await #expect(throws: ReallmError.modelRequired) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")]), core: makeCore())
            }
            #expect(!ScriptedHTTP.recorded().contains { $0.url.hasSuffix("/chat/completions") })
        }

        private func makeCore() -> ReallmCore {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScriptedHTTP.self]
            configuration.urlCache = nil
            return ReallmCore(
                appKey: "proj-key",
                baseURL: URL(string: "http://127.0.0.1:8000")!,
                session: URLSession(configuration: configuration),
                appAttest: FakeAppAttest(isSupported: false),
                keyStore: MemoryKeyStore(),
                developerToken: "dev-token"
            )
        }
    }
}
