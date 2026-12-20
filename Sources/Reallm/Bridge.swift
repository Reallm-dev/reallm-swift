//
//  Bridge.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

struct InferenceRoute: Equatable, Sendable {
    var scheme: String
    var host: String
    var port: Int
    var basePath: String

    init(baseURL: URL) {
        let baseURL = ReallmCore.apiRoot(baseURL)
        let scheme = baseURL.scheme ?? "https"
        self.scheme = scheme
        self.host = baseURL.host ?? "api.reallm.dev"
        self.port = baseURL.port ?? (scheme == "http" ? 80 : 443)
        let prefix = baseURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.basePath = prefix.isEmpty ? "/v1" : "/" + prefix + "/v1"
    }

    static let entreeTokenHeader = "Reallm-Entree-Token"

    /// `POST /v1/chat/completions` on the configured origin, including a non-default port.
    func chatCompletionsURL() -> URL {
        url(path: "chat/completions")
    }

    /// `/v1/<path>` on the configured origin.
    func url(path: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        let parts = [basePath, path].map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }.filter { !$0.isEmpty }
        components.path = "/" + parts.joined(separator: "/")
        return components.url!
    }
}

final class Bridge: Sendable {
    static let shared: Bridge = .init()

    /// Longer than the server's default 10-minute request deadline: retries and
    /// fallback can take a while, and `invoke()` gets no keep-alives.
    static let chatTimeout: TimeInterval = 660

    func invoke(_ chat: Chat, core: ReallmCore) async throws -> ChatResponse {
        try await ToolLoop(chat: chat, transport: ChatTransport(core: core), streaming: false, emit: { _ in }).run()
    }

    func invokeStructured<T: Structured>(_ chat: Chat, as type: T.Type, core: ReallmCore) async throws -> T {
        let schema = JSONValue(any: T.jsonSchema) ?? .object(["type": .string("object")])
        let format: JSONValue = .object([
            "type": .string("json_schema"),
            "json_schema": .object(["name": .string("output"), "schema": schema, "strict": .bool(true)]),
        ])
        let loop = ToolLoop(
            chat: chat, transport: ChatTransport(core: core), responseFormat: format, streaming: false, emit: { _ in }
        )
        let reply = try await loop.run()
        // The final turn's text: an earlier round's "Let me check…" is not the answer.
        let answer = reply.messages.last { $0.role == .assistant }?.text ?? ""
        return try Self.structuredDecoder.decode(T.self, from: Data(answer.utf8))
    }

    func stream(_ chat: Chat, core: Result<ReallmCore, Error>) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let loop = ToolLoop(
                        chat: chat, transport: ChatTransport(core: try core.get()), streaming: true,
                        emit: { continuation.yield($0) }
                    )
                    _ = try await loop.run()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Models on the device

    func invoke(_ chat: Chat, engine: any LocalChatEngine) async throws -> ChatResponse {
        try await engine.run(chat, responseSchema: nil, streaming: false, emit: { _ in })
    }

    func invokeStructured<T: Structured>(_ chat: Chat, as type: T.Type, engine: any LocalChatEngine) async throws -> T {
        let reply = try await engine.run(chat, responseSchema: T.jsonSchema, streaming: false, emit: { _ in })
        let answer = reply.messages.last { $0.role == .assistant }?.text ?? ""
        return try Self.structuredDecoder.decode(T.self, from: Data(answer.utf8))
    }

    func stream(_ chat: Chat, engine: any LocalChatEngine) -> AsyncThrowingStream<ChatEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    _ = try await engine.run(chat, responseSchema: nil, streaming: true, emit: { continuation.yield($0) })
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Dates in a structured reply are ISO-8601 strings: that is what the schema tells the model.
    static let structuredDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = ISO8601.date(from: raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO-8601 date: \(raw)")
            }
            return date
        }
        return decoder
    }()
}
