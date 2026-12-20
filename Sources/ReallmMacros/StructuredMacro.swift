//
//  StructuredMacro.swift
//  ReallmMacros
//

import Foundation
import SwiftSyntax
import SwiftSyntaxMacros

/// `@Structured`: a struct's or String enum's JSON schema, from its declaration.
public struct StructuredMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        let schema: String
        if let structure = declaration.as(StructDeclSyntax.self) {
            schema = try structSchema(structure)
        } else if let enumeration = declaration.as(EnumDeclSyntax.self) {
            schema = try enumSchema(enumeration)
        } else {
            throw Problem(message: "@Structured goes on a struct, or an enum with String raw values.")
        }
        let access = declaration.modifiers.contains { ["public", "open"].contains($0.name.text) } ? "public " : ""
        // Nonisolated, so a module whose types default to the main actor can still use
        // the type from the SDK's own tasks.
        let conformance = protocols.isEmpty ? "" : ": nonisolated Reallm._MacroStructured"
        let source: DeclSyntax = """
            extension \(type.trimmed)\(raw: conformance) {
                \(raw: access)nonisolated static var jsonSchema: [String: any Sendable] {
                    \(raw: schema)
                }
            }
            """
        return [source.cast(ExtensionDeclSyntax.self)]
    }

    private static func structSchema(_ structure: StructDeclSyntax) throws -> String {
        let typeName = plainName(structure.name)
        var keys: [String: String] = [:]
        for member in structure.memberBlock.members {
            if let function = member.decl.as(InitializerDeclSyntax.self),
               function.signature.parameterClause.parameters.first?.firstName.text == "from" {
                throw Problem(message: "`\(typeName)` decodes itself (`init(from:)`), so @Structured can't know its JSON. Describe it by hand with `Structured`'s `jsonSchema`.")
            }
            // The JSON names in a `CodingKeys` enum win over the property names.
            if let keyEnum = member.decl.as(EnumDeclSyntax.self), keyEnum.name.text == "CodingKeys" {
                for caseMember in keyEnum.memberBlock.members {
                    guard let cases = caseMember.decl.as(EnumCaseDeclSyntax.self) else { continue }
                    for element in cases.elements {
                        let raw = element.rawValue?.value.as(StringLiteralExprSyntax.self)?.segments.trimmedDescription
                        keys[plainName(element.name)] = raw ?? plainName(element.name)
                    }
                }
            }
        }
        var properties: [String] = []
        for member in structure.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            if variable.modifiers.contains(where: { ["static", "class"].contains($0.name.text) }) { continue }
            let description = DocComment(variable.leadingTrivia).summary
            for binding in variable.bindings {
                if let accessors = binding.accessorBlock, !isObserverOnly(accessors) { continue }  // Computed.
                guard let identifier = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier else { continue }
                let name = plainName(identifier)
                if binding.initializer != nil, variable.bindingSpecifier.tokenKind == .keyword(.let) {
                    continue  // A `let` with a value isn't decoded.
                }
                guard let type = binding.typeAnnotation?.type else {
                    throw Problem(message: "Give `\(name)` a type, so @Structured can describe it.")
                }
                if refersTo(typeName, in: type) {
                    throw Problem(message: "`\(name)` holds a `\(typeName)` itself, and a strict JSON schema can't describe a type that contains itself.")
                }
                if !keys.isEmpty, keys[name] == nil { continue }  // Not in CodingKeys: not encoded.
                let expression = described(try schemaExpression(for: type, naming: name), description)
                properties.append("(\(literal(keys[name] ?? name)), \(expression))")
            }
        }
        return "Reallm._MacroSchema.object([\(properties.joined(separator: ", "))])"
    }

    private static func refersTo(_ name: String, in type: TypeSyntax) -> Bool {
        type.tokens(viewMode: .sourceAccurate).contains { plainName($0) == name }
    }

    private static func isObserverOnly(_ accessors: AccessorBlockSyntax) -> Bool {
        guard case .accessors(let list) = accessors.accessors else { return false }
        return list.allSatisfy { ["willSet", "didSet"].contains($0.accessorSpecifier.text) }
    }

    private static func enumSchema(_ enumeration: EnumDeclSyntax) throws -> String {
        let inherited = enumeration.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        guard inherited.contains("String") else {
            throw Problem(message: "Give `\(enumeration.name.text)` String raw values (`enum \(enumeration.name.text): String`), so its cases are sent as text.")
        }
        var values: [String] = []
        for member in enumeration.memberBlock.members {
            guard let cases = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in cases.elements {
                if element.parameterClause != nil {
                    throw Problem(message: "`\(plainName(element.name))` has associated values, which @Structured can't describe.")
                }
                if let raw = element.rawValue?.value.as(StringLiteralExprSyntax.self) {
                    values.append(raw.segments.trimmedDescription)
                } else {
                    values.append(plainName(element.name))
                }
            }
        }
        return "Reallm._MacroSchema.enumeration([\(values.map(literal).joined(separator: ", "))])"
    }
}
