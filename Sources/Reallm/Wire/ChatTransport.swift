//
//  ChatTransport.swift
//  Reallm
//

import Foundation

/// One request to `POST /v1/chat/completions`, buffered or streamed, and what came back.
///
/// The server's rules for both: a failed request has a non-2xx status and an error body.
/// A failure after an accepted reply is a top-level `error`, in the body or in a stream
/// event. A finished stream ends with `data: [DONE]`; one that ends without it was cut off.
struct ChatTransport: Sendable {
    let core: ReallmCore

    /// The largest error body kept, and the longest stream line read.
    static let bodyLimit = 16 * 1024

    func send(_ body: JSONValue) async throws -> WireReply {
        let (request, ticket) = try await request(body)
        return try await counting(ticket, streamed: false) { counted in
            let (data, response) = try await core.session.data(for: request)
            try await read(response, ticket: ticket, counted: &counted) { data.prefix(Self.bodyLimit) }
            return try Self.reply(from: data)
        }
    }

    private static func reply(from data: Data) throws -> WireReply {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ReallmError.invalidResponse
        }
        if let failure = ReallmError.replyFailure(in: object) { throw failure }
        guard let reply = try? JSONValue(parsing: data), let parsed = WireReply(reply) else {
            throw ReallmError.invalidResponse
        }
        if let reason = parsed.finishReason { try Self.check(finishReason: reason) }
        return parsed
    }

    /// Streams the reply, handing each chunk to `onChunk` as it arrives.
    func stream(_ body: JSONValue, onChunk: (WireChunk) async throws -> Void) async throws {
        let (request, ticket) = try await request(body)
        try await counting(ticket, streamed: true) { counted in
            let (bytes, response) = try await core.session.bytes(for: request)
            try await read(response, ticket: ticket, counted: &counted) { try await Self.collect(bytes) }
            try await Self.events(bytes, onChunk: onChunk)
        }
    }

    private static func events(_ bytes: URLSession.AsyncBytes, onChunk: (WireChunk) async throws -> Void) async throws {
        // Lines end at LF only: `AsyncBytes.lines` would also cut at U+2028 and U+2029,
        // which a provider's JSON may carry unescaped, and lose half an event.
        var lines = SSELines(bytes: bytes.makeAsyncIterator())
        var sawDone = false
        var first = true
        while let line = try await lines.next() {
            if first, line.hasPrefix("{") {
                // A JSON body where events were due: an error, or nothing the SDK can read.
                var text = line
                while let more = try await lines.next(), text.utf8.count < Self.bodyLimit { text += more }
                let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                throw object.flatMap(ReallmError.replyFailure(in:)) ?? .invalidResponse
            }
            first = false
            guard line.hasPrefix("data:") else { continue }  // Comments, event names, ids.
            var payload = line.dropFirst(5)
            if payload.first == " " { payload = payload.dropFirst() }
            if payload == "[DONE]" {
                sawDone = true
                break
            }
            let data = Data(payload.utf8)
            if payload.contains("\"error\""),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let failure = ReallmError.replyFailure(in: object) {
                throw failure
            }
            // An event that doesn't read would lose text, a tool call, or native content.
            guard let value = try? JSONValue(parsing: data), let chunk = WireChunk(value) else {
                throw ReallmError.invalidResponse
            }
            try await onChunk(chunk)
        }
        try Task.checkCancellation()
        if !sawDone {
            throw ReallmError.replyFailed(code: "stream_interrupted", message: "The stream ended before the reply finished")
        }
    }

    /// A finish reason that ends the reply as a failure: an error, or the provider's own
    /// content filter, which an app sees the same as a safeguard's block.
    static func check(finishReason: String) throws {
        switch finishReason {
        case "error": throw ReallmError.replyFailed(code: nil, message: nil)
        case "content_filter": throw ReallmError.blocked
        default: break
        }
    }

    /// The request, with who it's for (`Reallm.userID`, `Reallm.plan`) read now: each round of a
    /// tool loop says it again.
    private func request(_ body: JSONValue) async throws -> (URLRequest, AllowanceStore.Ticket) {
        let entreeToken = try await core.attestation.entreeToken()
        var request = URLRequest(url: InferenceRoute(baseURL: core.baseURL).chatCompletionsURL())
        request.httpMethod = "POST"
        request.timeoutInterval = Bridge.chatTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(entreeToken, forHTTPHeaderField: InferenceRoute.entreeTokenHeader)
        let who = Identity.current()
        Identity.apply(who, to: &request)
        request.httpBody = try body.data()
        return (request, core.allowances.noteIdentity(who))
    }

    /// Runs one exchange (one round of a tool loop) and tells the allowance store how it went:
    /// a refusal, or the end of a reply the header counted, once the reply has been read or the
    /// stream has ended.
    private func counting<T>(
        _ ticket: AllowanceStore.Ticket, streamed: Bool,
        _ exchange: (inout AllowanceStore.Counted) async throws -> T
    ) async throws -> T {
        var counted = AllowanceStore.Counted()
        do {
            let value = try await exchange(&counted)
            core.allowances.replyEnded(counted, failed: false, streamed: streamed, ticket: ticket)
            return value
        } catch {
            core.allowances.absorb(error, ticket: ticket)
            core.allowances.replyEnded(counted, failed: true, streamed: streamed, ticket: ticket)
            throw error
        }
    }

    /// Checks the status, throwing the error body as a rejection, and takes the allowances header.
    private func read(
        _ response: URLResponse, ticket: AllowanceStore.Ticket, counted: inout AllowanceStore.Counted,
        errorBody: () async throws -> Data
    ) async throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ReallmError.rejected(status: status, body: try await errorBody())
        }
        counted = core.allowances.absorb(response, ticket: ticket)
    }

    private static func collect(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= bodyLimit { break }
        }
        return data
    }
}

/// A stream's lines, split at LF with a trailing CR dropped, as server-sent events are.
struct SSELines {
    var bytes: URLSession.AsyncBytes.AsyncIterator
    private var buffer: [UInt8] = []

    init(bytes: URLSession.AsyncBytes.AsyncIterator) {
        self.bytes = bytes
    }

    mutating func next() async throws -> String? {
        while let byte = try await bytes.next() {
            if byte == 0x0A {
                return take()
            }
            buffer.append(byte)
            if buffer.count > ChatTransport.bodyLimit * 64 { throw ReallmError.invalidResponse }
        }
        return buffer.isEmpty ? nil : take()
    }

    private mutating func take() -> String {
        if buffer.last == 0x0D { buffer.removeLast() }
        defer { buffer.removeAll(keepingCapacity: true) }
        return String(decoding: buffer, as: UTF8.self)
    }
}

/// A buffered reply's first choice.
struct WireReply: Sendable {
    var text: String
    var reasoning: String
    var toolCalls: [ToolCall.Request]
    var native: JSONValue?
    var finishReason: String?
    var usage: ChatResponse.Usage

    init?(_ reply: JSONValue) {
        guard let choice = reply["choices"]?.array?.first, let message = choice["message"] else { return nil }
        text = message["content"]?.string ?? ""
        reasoning = message["reasoning_content"]?.string ?? message["reasoning"]?.string ?? ""
        toolCalls = (message["tool_calls"]?.array ?? []).compactMap { call in
            guard let id = call["id"]?.string, let function = call["function"],
                  let name = function["name"]?.string else { return nil }
            return ToolCall.Request(id: id, name: name, arguments: function["arguments"]?.string ?? "{}")
        }
        native = message["reallm"].flatMap { $0 == .null ? nil : $0 }
        finishReason = choice["finish_reason"]?.string
        usage = ChatResponse.Usage(reply["usage"])
    }
}

/// One stream chunk's first choice.
struct WireChunk: Sendable {
    struct ToolFragment: Sendable {
        var index: Int
        var id: String?
        var name: String?
        var arguments: String?
    }

    var text: String?
    var reasoning: String?
    var tools: [ToolFragment]
    var native: JSONValue?
    var finishReason: String?
    var usage: ChatResponse.Usage?

    init?(_ chunk: JSONValue) {
        let choice = chunk["choices"]?.array?.first
        let delta = choice?["delta"]
        text = delta?["content"]?.string
        reasoning = delta?["reasoning_content"]?.string ?? delta?["reasoning"]?.string
        tools = (delta?["tool_calls"]?.array ?? []).map { call in
            let index = call["index"]?.int ?? 0
            return ToolFragment(
                index: index, id: call["id"]?.string, name: call["function"]?["name"]?.string,
                arguments: call["function"]?["arguments"]?.string
            )
        }
        native = delta?["reallm"].flatMap { $0 == .null ? nil : $0 }
        finishReason = choice?["finish_reason"]?.string
        usage = chunk["usage"].flatMap { $0 == .null ? nil : ChatResponse.Usage($0) }
    }
}

extension ChatResponse.Usage {
    init(_ usage: JSONValue?) {
        func count(_ key: String) -> Int {
            usage?[key]?.int ?? 0
        }
        self.init(inputTokens: count("prompt_tokens"), outputTokens: count("completion_tokens"))
    }

    static func + (left: Self, right: Self) -> Self {
        Self(inputTokens: left.inputTokens + right.inputTokens, outputTokens: left.outputTokens + right.outputTokens)
    }
}
