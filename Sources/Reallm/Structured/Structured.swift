//
//  Structured.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

/// A type the model can produce, or a tool can take. Mark the type `@Structured` and
/// its schema is written for you.
public protocol Structured: Codable {
    /// The type's JSON schema, strict-compatible: every property required, optional
    /// ones nullable, no others allowed.
    static var jsonSchema: [String: any Sendable] { get }
}
