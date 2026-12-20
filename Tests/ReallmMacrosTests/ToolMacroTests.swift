import SwiftSyntaxMacros
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacrosTestSupport
import XCTest
@testable import ReallmMacros

private let macros: [String: Macro.Type] = ["Tool": ToolMacro.self, "Structured": StructuredMacro.self]
private let structured: [String: MacroSpec] = ["Structured": MacroSpec(type: StructuredMacro.self, conformances: ["Structured"])]

final class ToolMacroTests: XCTestCase {
    func testGlobalFunctionWithDocsAndADefault() {
        assertMacroExpansion(
            """
            /// Current weather for a city.
            ///
            /// Use it before suggesting clothes.
            /// - Parameters:
            ///   - city: The city to look up.
            ///   - unit: Celsius or Fahrenheit.
            /// - Returns: A short forecast.
            @Tool
            func getWeather(for city: String, unit: TempUnit = .celsius) async throws -> String { "" }
            """,
            expandedSource: """
            /// Current weather for a city.
            ///
            /// Use it before suggesting clothes.
            /// - Parameters:
            ///   - city: The city to look up.
            ///   - unit: Celsius or Fahrenheit.
            /// - Returns: A short forecast.
            func getWeather(for city: String, unit: TempUnit = .celsius) async throws -> String { "" }

            var $getWeather: Reallm._MacroTool {
                Reallm._MacroTool(
                    name: "getWeather",
                    description: "Current weather for a city.\\n\\nUse it before suggesting clothes.",
                    parameters: Reallm._MacroSchema.object([("city", Reallm._MacroSchema.describe(Reallm._MacroSchema.string(), "The city to look up.")), ("unit", Reallm._MacroSchema.describe(Reallm._MacroSchema.nullable(TempUnit.jsonSchema), "Celsius or Fahrenheit."))]),
                    strict: true
                ) { arguments in
                    let arguments = try Reallm._MacroCalling.arguments(arguments)
                    return try await Reallm._MacroCalling.output(getWeather(for: try arguments.value((String).self, "city"), unit: try arguments.value((TempUnit?).self, "unit") ?? .celsius))
                }
            }
            """,
            macros: macros
        )
    }

    func testMainActorMethodIsAwaitedWithItsNameAndNoArguments() {
        assertMacroExpansion(
            """
            @MainActor final class Closet {
                /// Clears the list.
                @Tool("clear_list")
                public func clear() {}
            }
            """,
            expandedSource: """
            @MainActor final class Closet {
                /// Clears the list.
                public func clear() {}

                public var $clear: Reallm._MacroTool {
                    Reallm._MacroTool(
                        name: "clear_list",
                        description: "Clears the list.",
                        parameters: Reallm._MacroSchema.object([]),
                        strict: true
                    ) { arguments in
                        _ = arguments
                        return try await Reallm._MacroCalling.output(self.clear())
                    }
                }
            }
            """,
            macros: macros
        )
    }

    func testStaticMethodOnAPlainStructIsCalledDirectly() {
        assertMacroExpansion(
            """
            struct Maths {
                /// Adds.
                /// - Parameter numbers: What to add.
                @Tool static func add(_ numbers: [Double]) -> Double { 0 }
            }
            """,
            expandedSource: """
            struct Maths {
                /// Adds.
                /// - Parameter numbers: What to add.
                static func add(_ numbers: [Double]) -> Double { 0 }

                static var $add: Reallm._MacroTool {
                    Reallm._MacroTool(
                        name: "add",
                        description: "Adds.",
                        parameters: Reallm._MacroSchema.object([("numbers", Reallm._MacroSchema.describe(Reallm._MacroSchema.array(Reallm._MacroSchema.number()), "What to add."))]),
                        strict: true
                    ) { arguments in
                        let arguments = try Reallm._MacroCalling.arguments(arguments)
                        return try await Reallm._MacroCalling.output(Self.add(try arguments.value(([Double]).self, "numbers")))
                    }
                }
            }
            """,
            macros: macros
        )
    }

    func testParametersAToolCantTakeAreRefused() {
        for (signature, message) in [
            ("func f(x: inout Int) {}", "`x` is inout, which a tool can't take."),
            ("func f(x: () -> Void) {}", "`x` is a function, which the model can't pass."),
            ("func f(x: [String: Int]) {}", "`x` is a dictionary, which a JSON schema can't describe with fixed fields. Use a @Structured type."),
            ("func f(x: Int...) {}", "`x` is variadic; take an array instead."),
        ] {
            assertMacroExpansion(
                "/// Does it.\n@Tool \(signature)",
                expandedSource: "/// Does it.\n\(signature)",
                diagnostics: [DiagnosticSpec(message: message, line: 2, column: 1)],
                macros: macros
            )
        }
    }

    func testAMissingDocCommentIsAWarning() {
        assertMacroExpansion(
            "@Tool func ping() {}",
            expandedSource: """
            func ping() {}

            var $ping: Reallm._MacroTool {
                Reallm._MacroTool(
                    name: "ping",
                    description: "",
                    parameters: Reallm._MacroSchema.object([]),
                    strict: true
                ) { arguments in
                    _ = arguments
                    return try await Reallm._MacroCalling.output(ping())
                }
            }
            """,
            diagnostics: [DiagnosticSpec(
                message: "Add a /// comment to `ping`: the model reads it to decide when to call this tool.",
                line: 1, column: 1, severity: .warning
            )],
            macros: macros
        )
    }
}

final class StructuredMacroTests: XCTestCase {
    func testStructPropertiesInOrderWithComments() {
        assertMacroExpansion(
            """
            @Structured
            public struct Outfit {
                /// What to wear on top.
                let top: String
                var layers: [Layer]
                let warm: Bool?
                let picked: Date
                let version = 2
                var summary: String { top }
                static let shared = 1
            }
            """,
            expandedSource: """
            public struct Outfit {
                /// What to wear on top.
                let top: String
                var layers: [Layer]
                let warm: Bool?
                let picked: Date
                let version = 2
                var summary: String { top }
                static let shared = 1
            }

            extension Outfit: nonisolated Reallm._MacroStructured {
                public nonisolated static var jsonSchema: [String: any Sendable] {
                    Reallm._MacroSchema.object([("top", Reallm._MacroSchema.describe(Reallm._MacroSchema.string(), "What to wear on top.")), ("layers", Reallm._MacroSchema.array(Layer.jsonSchema)), ("warm", Reallm._MacroSchema.nullable(Reallm._MacroSchema.boolean())), ("picked", Reallm._MacroSchema.date())])
                }
            }
            """,
            macroSpecs: structured
        )
    }

    func testBacktickedNamesAndCodingKeys() {
        assertMacroExpansion(
            """
            @Structured
            struct Item {
                let `type`: String
                let firstName: String
                let skipped: Int?
                enum CodingKeys: String, CodingKey {
                    case `type`
                    case firstName = "first_name"
                }
            }
            """,
            expandedSource: """
            struct Item {
                let `type`: String
                let firstName: String
                let skipped: Int?
                enum CodingKeys: String, CodingKey {
                    case `type`
                    case firstName = "first_name"
                }
            }

            extension Item: nonisolated Reallm._MacroStructured {
                nonisolated static var jsonSchema: [String: any Sendable] {
                    Reallm._MacroSchema.object([("type", Reallm._MacroSchema.string()), ("first_name", Reallm._MacroSchema.string())])
                }
            }
            """,
            macroSpecs: structured
        )
    }

    func testStringEnumListsItsRawValues() {
        assertMacroExpansion(
            """
            @Structured
            enum Sky: String {
                case clear, partlyCloudy = "partly cloudy"
            }
            """,
            expandedSource: """
            enum Sky: String {
                case clear, partlyCloudy = "partly cloudy"
            }

            extension Sky: nonisolated Reallm._MacroStructured {
                nonisolated static var jsonSchema: [String: any Sendable] {
                    Reallm._MacroSchema.enumeration(["clear", "partly cloudy"])
                }
            }
            """,
            macroSpecs: structured
        )
    }

    func testWhatStructuredCantDescribeIsRefused() {
        for (source, message) in [
            ("@Structured enum Sky {\n    case clear\n}", "Give `Sky` String raw values (`enum Sky: String`), so its cases are sent as text."),
            ("@Structured enum Sky: String {\n    case clear(Int)\n}", "`clear` has associated values, which @Structured can't describe."),
            ("@Structured class Box {\n}", "@Structured goes on a struct, or an enum with String raw values."),
            ("@Structured struct Box {\n    let tags: Set<String>\n}", "`tags` is a Set, which tools can't take. Use an array or a @Structured type."),
            ("@Structured struct Node {\n    let children: [Node]\n}", "`children` holds a `Node` itself, and a strict JSON schema can't describe a type that contains itself."),
            ("@Structured struct Box {\n    init(from decoder: Decoder) throws {}\n}", "`Box` decodes itself (`init(from:)`), so @Structured can't know its JSON. Describe it by hand with `Structured`'s `jsonSchema`."),
        ] {
            assertMacroExpansion(
                source,
                expandedSource: String(source.dropFirst("@Structured ".count)),
                diagnostics: [DiagnosticSpec(message: message, line: 1, column: 1)],
                macroSpecs: structured
            )
        }
    }
}
