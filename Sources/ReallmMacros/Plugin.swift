//
//  Plugin.swift
//  ReallmMacros
//

import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct ReallmMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [ToolMacro.self, StructuredMacro.self]
}
