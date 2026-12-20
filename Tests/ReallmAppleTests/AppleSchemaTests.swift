#if canImport(FoundationModels)
import Foundation
import FoundationModels
import Testing
@_spi(ReallmApple) @testable import Reallm
@testable import ReallmApple

@Structured enum Mood: String { case calm, busy }

@Structured struct Stop {
    /// Where it is.
    let place: String
    let minutes: Int?
}

@Structured struct Trip {
    let title: String
    let days: Int
    let budget: Double
    let booked: Bool
    let start: Date
    let mood: Mood
    let note: String?
    let stops: [Stop]
    let backup: Stop?
    let tags: [String?]
}

struct AppleSchemaTests {
    /// Apple's schema as JSON, to look inside.
    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    func encoded(_ json: Any, name: String = "Output") throws -> [String: Any] {
        let schema = try AppleSchema.generationSchema(from: json, name: name)
        let data = try JSONEncoder().encode(schema)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    func refusal(_ json: Any) -> String? {
        do {
            _ = try AppleSchema.generationSchema(from: json, name: "Output")
            return nil
        } catch ReallmError.unsupportedByAppleModel(let what) {
            return what
        } catch {
            return "other: \(error)"
        }
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func everyMacroShapeConverts() throws {
        let schema = try encoded(Trip.jsonSchema)
        let text = String(describing: schema)
        #expect(schema["type"] as? String == "object")
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["title", "days", "budget", "booked", "start", "mood", "note", "stops", "backup", "tags"])
        // Required and non-null properties are required; optional ones aren't.
        let required = Set(schema["required"] as? [String] ?? [])
        #expect(required.isSuperset(of: ["title", "days", "budget", "booked", "start", "mood", "stops", "tags"]))
        #expect(!required.contains("note"))
        #expect(!required.contains("backup"))
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func toolSchemasConvert() throws {
        let tool = Tool(name: "find", description: "Finds", parameters: [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "What to look for"] as [String: any Sendable],
                "limit": ["type": "integer", "minimum": 1, "maximum": 20] as [String: any Sendable],
            ] as [String: any Sendable],
            "required": ["query"],
        ]) { _ in .done }
        let schema = try encoded(tool.parametersObject, name: "find")
        let required = schema["required"] as? [String] ?? []
        #expect(required == ["query"])
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func definitionsAndReferences() throws {
        _ = try encoded([
            "type": "object",
            "properties": ["home": ["$ref": "#/$defs/Place"], "work": ["$ref": "#/$defs/Place"]],
            "required": ["home", "work"],
            "$defs": ["Place": ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]],
        ])
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func whatChangesTheOutputIsRefusedWithItsPath() {
        #expect(refusal(["type": "object", "properties": ["a": ["oneOf": [["type": "string"]]]]])
            == "Output.a has no type, which Apple's model can't follow.")
        #expect(refusal(["type": "object", "properties": ["a": ["type": "string", "minLength": 3]]])
            == "Output.a uses minLength, which Apple's model can't follow.")
        #expect(refusal(["type": "object", "additionalProperties": true])
            == "Output allows properties it doesn't name, which Apple's model can't follow.")
        #expect(refusal(["type": "array"]) == "Output is an array without items, which Apple's model can't follow.")
        #expect(refusal(["type": ["string", "integer"]])
            == "Output has several types (string, integer), which Apple's model can't follow.")
        #expect(refusal(["type": "object", "properties": ["a": ["$ref": "#/$defs/Missing"]]])
            == "Output.a refers to #/$defs/Missing, which isn't defined, which Apple's model can't follow.")
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func whatDoesntChangeTheOutputIsIgnored() throws {
        _ = try encoded([
            "type": "object", "title": "T", "$schema": "x", "additionalProperties": false,
            "properties": ["a": ["type": "string", "format": "uri", "default": "x"]], "required": ["a"],
        ])
    }

    @available(macOS 26.4, iOS 26.4, visionOS 26.4, *)
    @Test func boundsPatternsAndConstants() throws {
        _ = try encoded([
            "type": "object",
            "properties": [
                "n": ["type": "number", "minimum": 0.5, "maximum": 2],
                "code": ["type": "string", "pattern": "^[A-Z]{3}$"],
                "kind": ["type": "string", "const": "trip"],
                "list": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 3],
            ],
            "required": ["n", "code", "kind", "list"],
        ])
        #expect(refusal(["type": "integer", "minimum": 5, "maximum": 1]) == "Output has a minimum above its maximum, which Apple's model can't follow.")
    }
}
#endif
