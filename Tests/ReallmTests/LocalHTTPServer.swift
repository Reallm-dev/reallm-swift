import Foundation
import Network

/// An HTTP server on 127.0.0.1 that answers each request with the next scripted reply.
///
/// For streams: the OpenAI client streams on a `URLSession` of its own, which `ScriptedHTTP`
/// cannot reach. One connection per request, closed after the reply.
final class LocalHTTPServer: @unchecked Sendable {
    enum Reply: Sendable {
        case json(status: Int, String)
        /// Server-sent events, one HTTP chunk per piece. `drop` closes the connection
        /// after the pieces without the chunk that ends the body.
        case events([String], drop: Bool = false)
    }

    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    let baseURL: URL
    private let listener: NWListener
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var replies: [Reply]
    private var seen: [Request] = []

    init(_ replies: Reply...) async throws {
        self.replies = replies
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "LocalHTTPServer")
        self.listener = listener
        self.queue = queue
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { continuation.resume(returning: listener.port ?? 0) }
                case .failed(let error):
                    once.run { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: queue)
        }
        baseURL = URL(string: "http://127.0.0.1:\(port.rawValue)")!
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
    }

    deinit {
        listener.cancel()
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    // MARK: - Serving

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                respond(to: request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                read(connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: Request, on connection: NWConnection) {
        let reply: Reply = {
            lock.lock()
            defer { lock.unlock() }
            seen.append(request)
            return replies.isEmpty ? .json(status: 599, #"{"error":"no_scripted_reply"}"#) : replies.removeFirst()
        }()
        switch reply {
        case .json(let status, let text):
            let body = Data(text.utf8)
            let head = Self.head(status, ["Content-Type": "application/json", "Content-Length": "\(body.count)"])
            connection.send(content: head + body, completion: .contentProcessed { _ in connection.cancel() })
        case .events(let pieces, let drop):
            connection.send(
                content: Self.head(200, ["Content-Type": "text/event-stream", "Transfer-Encoding": "chunked"]),
                completion: .idempotent
            )
            for piece in pieces {
                let data = Data(piece.utf8)
                connection.send(
                    content: Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8),
                    completion: .idempotent
                )
            }
            if drop {
                connection.send(content: nil, completion: .contentProcessed { _ in connection.cancel() })
            } else {
                connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    private static func head(_ status: Int, _ fields: [String: String]) -> Data {
        var text = "HTTP/1.1 \(status) Scripted\r\nConnection: close\r\n"
        for (name, value) in fields { text += "\(name): \(value)\r\n" }
        return Data((text + "\r\n").utf8)
    }

    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers.first { $0.key.lowercased() == "content-length" }?.value ?? "") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(body.prefix(length)))
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}
