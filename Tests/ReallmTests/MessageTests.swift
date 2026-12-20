import Foundation
import Testing
@testable import Reallm

/// Messages save and restore exactly, and go to the server in OpenAI's format.
struct MessageTests {
    static let native: JSONValue = .object([
        "provider": .string("p-1"), "model": .string("claude-opus-5-5"), "format": .string("anthropic"),
        "content": .array([
            .object(["type": .string("thinking"), "thinking": .string(""), "signature": .string("EqQB")]),
            .object(["type": .string("tool_use"), "id": .string("toolu_1"), "name": .string("weather"),
                     "input": .object(["city": .string("Kyiv"), "days": .number(3)])]),
        ]),
    ])

    static let conversation: [Message] = [
        .system("Be brief."),
        .user("Look", images: [.url("https://example.com/a.png"), .data(Data([0x89, 0x50, 0x4E, 0x47]))]),
        Message(role: .assistant, text: "", toolCalls: [.init(id: "toolu_1", name: "weather", arguments: #"{"city":"Kyiv"}"#)],
                native: native),
        .tool(callId: "toolu_1", output: ToolOutput("Rain"), isError: false),
        .tool(callId: "toolu_2", output: ToolOutput("Error: no"), isError: true),
        .assistant("Take a coat."),
    ]

    @Test func messagesRoundTripThroughCodableExactly() throws {
        let saved = try JSONEncoder().encode(Self.conversation)
        let restored = try JSONDecoder().decode([Message].self, from: saved)
        #expect(restored == Self.conversation)
        #expect(restored[2].native == Self.native)
    }

    @Test func wireShapesAreOpenAIsWithReallmsFields() throws {
        let wire = Self.conversation.map(\.wire)
        #expect(wire[0] == .object(["role": .string("system"), "content": .string("Be brief.")]))
        #expect(wire[1]["content"]?.array?.count == 3)
        #expect(wire[2]["content"] == .null)
        #expect(wire[2]["reallm"] == Self.native)
        #expect(wire[2]["tool_calls"]?.array?.first?["function"]?["name"] == .string("weather"))
        #expect(wire[3] == .object(["role": .string("tool"), "tool_call_id": .string("toolu_1"), "content": .string("Rain")]))
        #expect(wire[4]["is_error"] == .bool(true))
        #expect(wire[5]["reallm"] == nil)
    }

    @Test func bigIntegersInNativeContentComeBackExactly() throws {
        let value = try JSONValue(parsing: Data(#"{"id":12345678901234567890,"temp":-0.1}"#.utf8))
        #expect(String(decoding: try value.data(), as: UTF8.self) == #"{"id":12345678901234567890,"temp":-0.1}"#)
    }

    @Test func jsonValueWritesSortedKeysAndWholeNumbers() throws {
        let value = try JSONValue(parsing: Data(#"{"b":1,"a":{"d":2.5,"c":true}}"#.utf8))
        #expect(String(decoding: try value.data(), as: UTF8.self) == #"{"a":{"c":true,"d":2.5},"b":1}"#)
    }
}
