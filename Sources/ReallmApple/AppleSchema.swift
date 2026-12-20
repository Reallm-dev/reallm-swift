//
//  AppleSchema.swift
//  ReallmApple
//

#if canImport(FoundationModels) && !os(tvOS)
import Foundation
import FoundationModels
@_spi(ReallmApple) import Reallm

/// A tool's or a `@Structured` type's JSON schema as Apple's `GenerationSchema`.
///
/// Covers what `@Tool` and `@Structured` write (objects, strings, enums, numbers, Booleans,
/// arrays, nullable values, dates as ISO-8601 text) and the common hand-written extras
/// (`$defs` and `$ref`, `anyOf`, `const`, `pattern`, numeric bounds, array lengths).
/// Anything else that would change what the model may produce is refused, naming
/// where it is, rather than dropped.
@available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *)
enum AppleSchema {
    static func generationSchema(from json: Any, name: String) throws -> GenerationSchema {
        var converter = Converter(root: json as? [String: Any] ?? [:])
        let root = try converter.convert(json, path: name)
        do {
            return try GenerationSchema(root: root, dependencies: converter.dependencies)
        } catch {
            throw ReallmError.unsupportedByAppleModel("the schema for \(name) (\(error))")
        }
    }

    /// Keywords that don't change what the model may produce.
    static let ignored: Set<String> = [
        "description", "title", "$schema", "$id", "$comment", "default", "examples", "format", "strict",
        "$defs", "definitions",
    ]

    struct Converter {
        let root: [String: Any]
        var dependencies: [DynamicGenerationSchema] = []
        private var converted: Set<String> = []

        init(root: [String: Any]) {
            self.root = root
        }

        mutating func convert(_ value: Any, path: String) throws -> DynamicGenerationSchema {
            let (schema, nullable) = try convertAllowingNull(value, path: path)
            return nullable ? DynamicGenerationSchema(name: path + "OrNull", anyOf: [schema, .null]) : schema
        }

        /// The schema, and whether it also allows null (`type: [x, "null"]`, or `anyOf` with null).
        mutating func convertAllowingNull(_ value: Any, path: String) throws -> (DynamicGenerationSchema, Bool) {
            guard let schema = value as? [String: Any] else { throw refused("isn't a schema object", at: path) }

            if let reference = schema["$ref"] as? String {
                try checkOnly(schema, allows: ["$ref"], at: path)
                return (try referenced(reference, at: path), false)
            }

            if let branches = schema["anyOf"] as? [Any] {
                try checkOnly(schema, allows: ["anyOf"], at: path)
                let real = branches.filter { !Self.isNull($0) }
                let nullable = real.count < branches.count
                guard !real.isEmpty else { throw refused("only allows null", at: path) }
                if real.count == 1 { return (try convert(real[0], path: path), nullable) }
                let choices = try real.enumerated().map { index, branch in try convert(branch, path: "\(path)\(index + 1)") }
                return (DynamicGenerationSchema(name: path, anyOf: choices), nullable)
            }

            var nullable = false
            let type: String
            if let single = schema["type"] as? String {
                type = single
            } else if let several = schema["type"] as? [String] {
                let real = several.filter { $0 != "null" }
                guard real.count == 1 else { throw refused("has several types (\(several.joined(separator: ", ")))", at: path) }
                nullable = real.count < several.count
                type = real[0]
            } else {
                throw refused("has no type", at: path)
            }

            switch type {
            case "string": return (try string(schema, at: path), nullable)
            case "integer": return (try integer(schema, at: path), nullable)
            case "number": return (try number(schema, at: path), nullable)
            case "boolean":
                try checkOnly(schema, allows: ["type"], at: path)
                return (DynamicGenerationSchema(type: Bool.self), nullable)
            case "array": return (try array(schema, at: path), nullable)
            case "object": return (try object(schema, at: path), nullable)
            case "null": throw refused("only allows null", at: path)
            default: throw refused("has the type \(type)", at: path)
            }
        }

        private mutating func string(_ schema: [String: Any], at path: String) throws -> DynamicGenerationSchema {
            try checkOnly(schema, allows: ["type", "enum", "const", "pattern"], at: path)
            if let values = schema["enum"] {
                guard let strings = values as? [String], !strings.isEmpty else {
                    throw refused("has an enum that isn't a list of strings", at: path)
                }
                return DynamicGenerationSchema(name: path, anyOf: strings)
            }
            if let constant = schema["const"] {
                guard let text = constant as? String else { throw refused("has a const that isn't a string", at: path) }
                return DynamicGenerationSchema(type: String.self, guides: [.constant(text)])
            }
            if let pattern = schema["pattern"] {
                guard let text = pattern as? String, let regex = try? Regex(text) else {
                    throw refused("has a pattern Apple's model can't follow", at: path)
                }
                return DynamicGenerationSchema(type: String.self, guides: [.pattern(regex)])
            }
            return DynamicGenerationSchema(type: String.self)
        }

        private func integer(_ schema: [String: Any], at path: String) throws -> DynamicGenerationSchema {
            try checkOnly(schema, allows: ["type", "minimum", "maximum"], at: path)
            let minimum = try bound(schema["minimum"], at: path).map { Int(exactly: $0.rounded(.up)) ?? Int.min }
            let maximum = try bound(schema["maximum"], at: path).map { Int(exactly: $0.rounded(.down)) ?? Int.max }
            var guides: [GenerationGuide<Int>] = []
            switch (minimum, maximum) {
            case let (low?, high?):
                guard low <= high else { throw refused("has a minimum above its maximum", at: path) }
                guides = [.range(low...high)]
            case let (low?, nil): guides = [.minimum(low)]
            case let (nil, high?): guides = [.maximum(high)]
            case (nil, nil): break
            }
            return DynamicGenerationSchema(type: Int.self, guides: guides)
        }

        private func number(_ schema: [String: Any], at path: String) throws -> DynamicGenerationSchema {
            try checkOnly(schema, allows: ["type", "minimum", "maximum"], at: path)
            let minimum = try bound(schema["minimum"], at: path)
            let maximum = try bound(schema["maximum"], at: path)
            var guides: [GenerationGuide<Double>] = []
            switch (minimum, maximum) {
            case let (low?, high?):
                guard low <= high else { throw refused("has a minimum above its maximum", at: path) }
                guides = [.range(low...high)]
            case let (low?, nil): guides = [.minimum(low)]
            case let (nil, high?): guides = [.maximum(high)]
            case (nil, nil): break
            }
            return DynamicGenerationSchema(type: Double.self, guides: guides)
        }

        private mutating func array(_ schema: [String: Any], at path: String) throws -> DynamicGenerationSchema {
            try checkOnly(schema, allows: ["type", "items", "minItems", "maxItems"], at: path)
            guard let items = schema["items"] else { throw refused("is an array without items", at: path) }
            let minimum = try count(schema["minItems"], at: path)
            let maximum = try count(schema["maxItems"], at: path)
            return DynamicGenerationSchema(
                arrayOf: try convert(items, path: path + "Item"), minimumElements: minimum, maximumElements: maximum
            )
        }

        private mutating func object(_ schema: [String: Any], at path: String) throws -> DynamicGenerationSchema {
            try checkOnly(schema, allows: ["type", "properties", "required", "additionalProperties"], at: path)
            if let additional = schema["additionalProperties"], (additional as? Bool) != false {
                throw refused("allows properties it doesn't name", at: path)
            }
            let properties = schema["properties"] as? [String: Any] ?? [:]
            let required = schema["required"] as? [String] ?? []
            // The model writes properties in this order: as written (the macros list every
            // property in `required`, in order), then the rest by name.
            let order = required.filter { properties[$0] != nil } + properties.keys.filter { !required.contains($0) }.sorted()
            let fields = try order.map { key -> DynamicGenerationSchema.Property in
                let value = properties[key]!
                let (property, nullable) = try convertAllowingNull(value, path: "\(path).\(key)")
                return DynamicGenerationSchema.Property(
                    name: key, description: Self.description(of: value),
                    schema: property, isOptional: nullable || !required.contains(key)
                )
            }
            return DynamicGenerationSchema(name: path, description: Self.description(of: schema), properties: fields)
        }

        private mutating func referenced(_ reference: String, at path: String) throws -> DynamicGenerationSchema {
            let prefixes = ["#/$defs/", "#/definitions/"]
            guard let prefix = prefixes.first(where: reference.hasPrefix) else {
                throw refused("refers to \(reference), outside this schema's definitions", at: path)
            }
            let name = String(reference.dropFirst(prefix.count))
            let table = (root[prefix == "#/$defs/" ? "$defs" : "definitions"] as? [String: Any]) ?? [:]
            guard let definition = table[name] else { throw refused("refers to \(reference), which isn't defined", at: path) }
            if !converted.contains(name) {
                converted.insert(name)
                // A definition is named by its key, which is how references find it.
                var named = try convert(definition, path: name)
                if !(definition is [String: Any] && (definition as! [String: Any])["type"] as? String == "object") {
                    named = DynamicGenerationSchema(name: name, anyOf: [named])
                }
                dependencies.append(named)
            }
            return DynamicGenerationSchema(referenceTo: name)
        }

        // MARK: Checks

        private func checkOnly(_ schema: [String: Any], allows allowed: Set<String>, at path: String) throws {
            let unknown = Set(schema.keys).subtracting(allowed).subtracting(AppleSchema.ignored)
            if let first = unknown.sorted().first {
                throw refused("uses \(first)", at: path)
            }
        }

        private func bound(_ value: Any?, at path: String) throws -> Double? {
            guard let value else { return nil }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw refused("has a bound that isn't a number", at: path)
            }
            return number.doubleValue
        }

        private func count(_ value: Any?, at path: String) throws -> Int? {
            guard let value else { return nil }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = Int(exactly: number.doubleValue), count >= 0 else {
                throw refused("has an item count that isn't a whole number", at: path)
            }
            return count
        }

        private func refused(_ what: String, at path: String) -> ReallmError {
            .unsupportedByAppleModel("\(path) \(what), which Apple's model can't follow.")
        }

        static func isNull(_ value: Any) -> Bool {
            (value as? [String: Any])?["type"] as? String == "null"
        }

        /// The description, with what a format means said in words.
        static func description(of value: Any) -> String? {
            guard let schema = value as? [String: Any] else { return nil }
            let text = schema["description"] as? String
            guard let format = schema["format"] as? String else { return text }
            let hint = format == "date-time" ? "An ISO-8601 date and time." : "Format: \(format)."
            return [text, hint].compactMap { $0 }.joined(separator: " ")
        }
    }
}
#endif
