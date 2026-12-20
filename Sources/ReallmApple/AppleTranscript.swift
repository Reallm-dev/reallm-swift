//
//  AppleTranscript.swift
//  ReallmApple
//

#if canImport(FoundationModels) && !os(tvOS)
import Foundation
import FoundationModels
import ImageIO
@_spi(ReallmApple) import Reallm

/// A `Chat`'s messages as Apple's session takes them: instructions, the history as
/// transcript entries, and the last user message as the prompt to answer.
@available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *)
struct AppleConversation {
    var instructions: String?
    var history: [Transcript.Entry]
    var prompt: Message

    /// - Throws: `ReallmError.unsupportedByAppleModel` for what Apple's session can't take.
    init(messages: [Message]) throws {
        guard let last = messages.last else {
            throw ReallmError.unsupportedByAppleModel("a chat without messages.")
        }
        if messages.contains(where: { $0.role == .prompt }) {
            throw ReallmError.unsupportedByAppleModel(
                "Prompts. A Prompt's text stays on the Reallm server, so it only runs on cloud models."
            )
        }
        guard last.role == .user else {
            throw ReallmError.unsupportedByAppleModel(
                "a chat whose last message isn't from the user. Apple's model answers a user message."
            )
        }

        let leading = messages.prefix { $0.role == .system }
        if messages.dropFirst(leading.count).contains(where: { $0.role == .system }) {
            throw ReallmError.unsupportedByAppleModel("system messages after the first user message.")
        }
        let joined = leading.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        instructions = joined.isEmpty ? nil : joined

        var entries: [Transcript.Entry] = []
        var toolNames: [String: String] = [:]
        for message in messages.dropFirst(leading.count).dropLast() {
            switch message.role {
            case .user:
                entries.append(.prompt(Transcript.Prompt(segments: try Self.segments(message.text, images: message.images))))
            case .assistant:
                // Native content (a cloud provider's thinking) can't go to Apple's model and is left out.
                if !message.text.isEmpty {
                    entries.append(.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: message.text))])))
                }
                if !message.toolCalls.isEmpty {
                    let calls = message.toolCalls.map { request in
                        toolNames[request.id] = request.name
                        return Transcript.ToolCall(
                            id: request.id, toolName: request.name, arguments: Self.content(json: request.arguments)
                        )
                    }
                    entries.append(.toolCalls(Transcript.ToolCalls(calls)))
                }
            case .tool:
                guard message.images.isEmpty else {
                    throw ReallmError.unsupportedByAppleModel("images in tool results.")
                }
                let id = message.toolCallId ?? ""
                entries.append(.toolOutput(Transcript.ToolOutput(
                    id: id, toolName: toolNames[id] ?? "", segments: [.text(.init(content: message.text))]
                )))
            case .system, .prompt:
                break
            }
        }
        history = entries
        prompt = last
        _ = try Self.segments(last.text, images: last.images)
    }

    /// The whole transcript a session starts from: instructions with the tools, then the history.
    func transcript(tools: [any FoundationModels.Tool]) -> Transcript {
        var entries: [Transcript.Entry] = []
        if instructions != nil || !tools.isEmpty {
            entries.append(.instructions(Transcript.Instructions(
                segments: instructions.map { [.text(.init(content: $0))] } ?? [],
                toolDefinitions: tools.map { Transcript.ToolDefinition(tool: $0) }
            )))
        }
        return Transcript(entries: entries + history)
    }

    /// The last user message as Apple's prompt: its text, then its images.
    func promptContent() throws -> FoundationModels.Prompt {
        let text = prompt.text
        guard !prompt.images.isEmpty else { return FoundationModels.Prompt(text) }
        guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
            throw ReallmError.unsupportedByAppleModel("images before OS 27.")
        }
        let attachments = try prompt.images.map { Attachment(try Self.cgImage($0)) }
        return FoundationModels.Prompt {
            text
            attachments
        }
    }

    // MARK: Pieces

    static func segments(_ text: String, images: [ImageInput]) throws -> [Transcript.Segment] {
        var segments: [Transcript.Segment] = text.isEmpty ? [] : [.text(.init(content: text))]
        guard !images.isEmpty else { return segments }
        guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
            throw ReallmError.unsupportedByAppleModel("images before OS 27.")
        }
        for image in images {
            segments.append(.attachment(.init(content: .image(Transcript.ImageAttachment(try cgImage(image))))))
        }
        return segments
    }

    static func cgImage(_ image: ImageInput) throws -> CGImage {
        guard case .data(let data) = image else {
            throw ReallmError.unsupportedByAppleModel("images by URL. Pass the image's data (ImageInput.data).")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ReallmError.unsupportedByAppleModel("an image it couldn't read.")
        }
        return decoded
    }

    /// Tool arguments as Apple's content; an argument string that isn't JSON becomes an empty object.
    static func content(json: String) -> GeneratedContent {
        (try? GeneratedContent(json: json)) ?? GeneratedContent(properties: [:])
    }
}
#endif
