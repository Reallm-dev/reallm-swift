//
//  Schema.swift
//  ReallmMacros
//

import Foundation
import SwiftDiagnostics
import SwiftSyntax

/// A name as written, without the backticks that let `type` or `default` be one.
func plainName(_ token: TokenSyntax) -> String {
    token.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
}

/// A sentence the compiler shows, as an error or a warning.
struct Problem: Error, DiagnosticMessage {
    let message: String
    var severity: DiagnosticSeverity = .error
    var diagnosticID: MessageID { MessageID(domain: "ReallmMacros", id: message) }
}

/// The `_ToolSchema` expression for a Swift type, or a problem naming what can't be one.
func schemaExpression(for type: TypeSyntax, naming name: String) throws -> String {
    let schema = "Reallm._MacroSchema"
    if let optional = type.as(OptionalTypeSyntax.self) {
        return "\(schema).nullable(\(try schemaExpression(for: optional.wrappedType, naming: name)))"
    }
    if let optional = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
        return "\(schema).nullable(\(try schemaExpression(for: optional.wrappedType, naming: name)))"
    }
    if let array = type.as(ArrayTypeSyntax.self) {
        return "\(schema).array(\(try schemaExpression(for: array.element, naming: name)))"
    }
    if type.is(DictionaryTypeSyntax.self) {
        throw Problem(message: "`\(name)` is a dictionary, which a JSON schema can't describe with fixed fields. Use a @Structured type.")
    }
    if let identifier = type.as(IdentifierTypeSyntax.self) {
        let arguments = identifier.genericArgumentClause?.arguments.compactMap { $0.argument.as(TypeSyntax.self) } ?? []
        switch identifier.name.text {
        case "String", "Character", "Substring": return "\(schema).string()"
        case "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64":
            return "\(schema).integer()"
        case "Double", "Float", "Float32", "Float64", "CGFloat", "Decimal": return "\(schema).number()"
        case "Bool": return "\(schema).boolean()"
        case "Date": return "\(schema).date()"
        case "Optional" where arguments.count == 1:
            return "\(schema).nullable(\(try schemaExpression(for: arguments[0], naming: name)))"
        case "Array" where arguments.count == 1:
            return "\(schema).array(\(try schemaExpression(for: arguments[0], naming: name)))"
        case "Dictionary", "Set":
            throw Problem(message: "`\(name)` is a \(identifier.name.text), which tools can't take. Use an array or a @Structured type.")
        default:
            return "\(type.trimmedDescription).jsonSchema"
        }
    }
    if type.is(MemberTypeSyntax.self) {
        return "\(type.trimmedDescription).jsonSchema"
    }
    throw Problem(message: "`\(name)` has a type tools can't take: use String, a number, Bool, Date, an array, an optional, or a @Structured type.")
}

/// A schema with a description, when there is one.
func described(_ expression: String, _ description: String?) -> String {
    guard let description, !description.isEmpty else { return expression }
    return "Reallm._MacroSchema.describe(\(expression), \(literal(description)))"
}

/// A Swift string literal for any text.
func literal(_ text: String) -> String {
    var escaped = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\\": escaped += "\\\\"
        case "\"": escaped += "\\\""
        case "\n": escaped += "\\n"
        case "\r": escaped += "\\r"
        case "\t": escaped += "\\t"
        default: escaped.unicodeScalars.append(scalar)
        }
    }
    return "\"\(escaped)\""
}

/// A declaration's `///` (or `/** */`) comment: its summary, and what it says about
/// each parameter.
struct DocComment {
    var summary = ""
    var parameters: [String: String] = [:]

    init(_ trivia: Trivia) {
        var lines: [String] = []
        for piece in trivia {
            switch piece {
            case .docLineComment(let text):
                var line = text.dropFirst(3)
                if line.first == " " { line = line.dropFirst() }
                lines.append(String(line))
            case .docBlockComment(let text):
                let body = text.dropFirst(3).dropLast(2)
                lines += body.split(separator: "\n", omittingEmptySubsequences: false).map {
                    var line = $0.drop { $0 == " " || $0 == "\t" }
                    if line.first == "*" { line = line.dropFirst().drop { $0 == " " } }
                    return String(line)
                }
            default:
                continue
            }
        }

        var summary: [String] = []
        var current: String?
        var inList = false
        var inOtherSection = false
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("- Parameters:") {
                inList = true
                inOtherSection = false
                current = nil
                continue
            }
            if line.hasPrefix("- Parameter ") {
                let rest = line.dropFirst("- Parameter ".count)
                if let colon = rest.firstIndex(of: ":") {
                    let name = String(rest[..<colon]).trimmingCharacters(in: .whitespaces)
                    parameters[name] = rest[rest.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    current = name
                }
                inList = false
                inOtherSection = false
                continue
            }
            if line.hasPrefix("- Returns") || line.hasPrefix("- Throws") || line.hasPrefix("- Note") || line.hasPrefix("- Important") {
                inList = false
                inOtherSection = true
                current = nil
                continue
            }
            if inList, line.hasPrefix("- "), let colon = line.firstIndex(of: ":") {
                let name = String(line[line.index(line.startIndex, offsetBy: 2)..<colon]).trimmingCharacters(in: .whitespaces)
                parameters[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                current = name
                continue
            }
            if let name = current, !line.isEmpty {
                parameters[name, default: ""] += " " + line
                continue
            }
            if !inList, !inOtherSection, current == nil {
                summary.append(line)
            }
        }
        self.summary = summary
            .split(separator: "", omittingEmptySubsequences: true)
            .map { $0.joined(separator: " ") }
            .joined(separator: "\n\n")
    }
}

extension Trivia {
    var hasDocComment: Bool {
        contains { piece in
            if case .docLineComment = piece { return true }
            if case .docBlockComment = piece { return true }
            return false
        }
    }
}
