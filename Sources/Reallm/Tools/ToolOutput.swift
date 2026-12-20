//
//  ToolOutput.swift
//  Reallm
//

import Foundation

/// What a tool hands back to the model: text, and images if it has any.
public struct ToolOutput: Sendable, Equatable, Codable {
    public let text: String
    public let images: [ImageInput]

    public init(_ text: String) {
        self.init(text: text, images: [])
    }

    public init(text: String, images: [ImageInput]) {
        self.text = text
        self.images = images
    }

    /// A value as JSON text, with sorted keys so the same value reads the same every time.
    public static func json<T: Encodable>(_ value: T) throws -> ToolOutput {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return ToolOutput(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    /// For a tool that returns nothing.
    public static let done = ToolOutput("Done.")
}
