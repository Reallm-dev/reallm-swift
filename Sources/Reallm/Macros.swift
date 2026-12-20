//
//  Macros.swift
//  Reallm
//

/// Makes a function a tool the model can call, as `$name`.
///
/// The doc comment is the tool's description, and each parameter's line under
/// `- Parameters:` describes it; the model reads both to decide when and how to call
/// it. Parameters can be `String`, numbers, `Bool`, `Date`, arrays and optionals of
/// those, or `@Structured` types. A parameter with a default value may be left out by
/// the model, and then gets that default.
///
/// ```swift
/// /// Current weather for a city.
/// /// - Parameters:
/// ///   - city: The city to look up.
/// @Tool
/// func getWeather(city: String) async throws -> String { … }
///
/// Chat(messages: messages, model: "alias-smart", tools: [$getWeather])
/// ```
///
/// On a method, `self.$name` is a tool that uses the object's state, which the
/// model never sees. The type must be `Sendable`, an actor, or `@MainActor`.
@attached(peer, names: prefixed(`$`))
public macro Tool(_ name: String? = nil) = #externalMacro(module: "ReallmMacros", type: "ToolMacro")

/// Makes a struct, or an enum with `String` raw values, a `Structured` type: the model
/// can be asked for one (`invoke(as:)`), and tools can take one. Its JSON schema comes
/// from the declaration, with each property's `///` comment as its description.
@attached(extension, conformances: Structured, names: named(jsonSchema))
public macro Structured() = #externalMacro(module: "ReallmMacros", type: "StructuredMacro")
