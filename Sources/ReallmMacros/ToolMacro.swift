//
//  ToolMacro.swift
//  ReallmMacros
//

import SwiftDiagnostics
import Foundation
import SwiftSyntax
import SwiftSyntaxMacros

/// `@Tool`: a function as a tool, `$name`.
public struct ToolMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let function = declaration.as(FunctionDeclSyntax.self) else {
            throw Problem(message: "@Tool goes on a function.")
        }
        let swiftName = plainName(function.name)
        let calledName = function.name.text
        let toolName = node.arguments?.as(LabeledExprListSyntax.self)?.first?
            .expression.as(StringLiteralExprSyntax.self)?.segments.trimmedDescription ?? swiftName

        let docs = DocComment(function.leadingTrivia)
        if docs.summary.isEmpty {
            context.diagnose(Diagnostic(node: node, message: Problem(
                message: "Add a /// comment to `\(swiftName)`: the model reads it to decide when to call this tool.",
                severity: .warning
            )))
        }

        var schema: [String] = []
        var fields: [String] = []
        var arguments: [String] = []
        for parameter in function.signature.parameterClause.parameters {
            let external = parameter.firstName.text
            let name = plainName(parameter.secondName ?? parameter.firstName)
            if parameter.ellipsis != nil {
                throw Problem(message: "`\(name)` is variadic; take an array instead.")
            }
            var type = parameter.type
            if let attributed = type.as(AttributedTypeSyntax.self) {
                if attributed.specifiers.contains(where: { $0.trimmedDescription == "inout" }) {
                    throw Problem(message: "`\(name)` is inout, which a tool can't take.")
                }
                type = attributed.baseType
            }
            if type.is(FunctionTypeSyntax.self) {
                throw Problem(message: "`\(name)` is a function, which the model can't pass.")
            }
            let optional = type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self)
            let fieldType = optional || parameter.defaultValue == nil ? type.trimmedDescription : "\(type.trimmedDescription)?"
            let fieldSchema = try schemaExpression(for: TypeSyntax(stringLiteral: fieldType), naming: name)
            schema.append("(\(literal(name)), \(described(fieldSchema, docs.parameters[name])))")
            fields.append(name)
            var value = "try arguments.value((\(fieldType)).self, \(literal(name)))"
            if let defaultValue = parameter.defaultValue?.value {
                value += " ?? \(defaultValue.trimmedDescription)"
            }
            arguments.append(external == "_" ? value : "\(external): \(value)")
        }

        let isStatic = function.modifiers.contains { ["static", "class"].contains($0.name.text) }
        let isMember = context.lexicalContext.contains { isTypeDeclaration($0) }
        let receiver = isStatic ? "Self." : isMember ? "self." : ""
        // `output` is async, so its `await` also covers a call into an actor or the main
        // actor, whether or not the macro can see that isolation (extensions, inherited).
        let call = "\(receiver)\(calledName)(\(arguments.joined(separator: ", ")))"

        let access = function.modifiers.first { ["public", "package", "internal", "fileprivate", "private"].contains($0.name.text) }
        let accessText = access.map { "\($0.name.text) " } ?? ""
        let staticText = isStatic ? "static " : ""
        let decode = fields.isEmpty
            ? "_ = arguments"
            : "let arguments = try Reallm._MacroCalling.arguments(arguments)"

        let peer: DeclSyntax = """
            \(raw: accessText)\(raw: staticText)var $\(raw: swiftName): Reallm._MacroTool {
                Reallm._MacroTool(
                    name: \(raw: literal(toolName)),
                    description: \(raw: literal(docs.summary)),
                    parameters: Reallm._MacroSchema.object([\(raw: schema.joined(separator: ", "))]),
                    strict: true
                ) { arguments in
                    \(raw: decode)
                    return try await Reallm._MacroCalling.output(\(raw: call))
                }
            }
            """
        return [peer]
    }

    private static func isTypeDeclaration(_ syntax: Syntax) -> Bool {
        syntax.is(StructDeclSyntax.self) || syntax.is(ClassDeclSyntax.self) || syntax.is(EnumDeclSyntax.self)
            || syntax.is(ActorDeclSyntax.self) || syntax.is(ExtensionDeclSyntax.self)
    }
}
