import Foundation
import Testing
@testable import Reallm

// Shared by the SDK's tests: scripted HTTP, a fake App Attest client, and an in-memory key store.

/// Every suite that uses `ScriptedHTTP`'s one queue nests here, so they never run at the same time.
@Suite(.serialized) enum ScriptedHTTPTests {}

func challengeJSON(_ hex: String) -> ScriptedHTTP.Exchange {
    .json(status: 200, #"{"challenge":"\#(hex)"}"#)
}

func entreeJSON(token: String, lifetime: TimeInterval) -> ScriptedHTTP.Exchange {
    let stamp = serverExpiry(Date().addingTimeInterval(lifetime))
    return .json(status: 200, #"{"entree_token":"\#(token)","expires_at":"\#(stamp)"}"#)
}

func errorJSON(status: Int, code: String) -> ScriptedHTTP.Exchange {
    .json(status: status, #"{"error":"\#(code)","detail":"fixture"}"#)
}

func serverExpiry(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date).replacingOccurrences(of: "Z", with: "+00:00")
}

func jsonObject(_ data: Data) throws -> [String: String] {
    try JSONSerialization.jsonObject(with: data) as? [String: String] ?? [:]
}

final class FakeAppAttest: AppAttestClient, @unchecked Sendable {
    let isSupported: Bool
    var attestation = Data("attest-object".utf8)
    var assertion = Data("assertion-object".utf8)
    var assertionError: Error?
    var generateKeyError: Error?
    private let lock = NSLock()
    private var attestedHashValues: [Data] = []
    private var attestedKeyIdValues: [String] = []
    private var assertedHashValues: [Data] = []
    private var generatedKeyValues: [String] = []

    init(isSupported: Bool = true) {
        self.isSupported = isSupported
    }

    var attestedHashes: [Data] { locked { attestedHashValues } }
    var attestedKeyIds: [String] { locked { attestedKeyIdValues } }
    var assertedHashes: [Data] { locked { assertedHashValues } }
    var generatedKeys: [String] { locked { generatedKeyValues } }

    func generateKey() async throws -> String {
        if let generateKeyError { throw generateKeyError }
        locked { generatedKeyValues.append("generated-key") }
        return "generated-key"
    }

    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        locked {
            attestedKeyIdValues.append(keyId)
            attestedHashValues.append(clientDataHash)
        }
        return attestation
    }

    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        locked { assertedHashValues.append(clientDataHash) }
        if let assertionError { throw assertionError }
        return assertion
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

final class MemoryKeyStore: AttestKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var deletedAccounts: [String] = []

    func read(_ account: String) -> String? {
        locked { values[account] }
    }

    func write(_ account: String, _ value: String) throws {
        locked { values[account] = value }
    }

    func delete(_ account: String) {
        locked {
            deletedAccounts.append(account)
            values[account] = nil
        }
    }

    var deleted: [String] { locked { deletedAccounts } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

final class ScriptedHTTP: URLProtocol, @unchecked Sendable {
    struct Exchange: Sendable {
        var status: Int
        var body: Data
        var failure: Bool
        /// Response headers besides `Content-Type`.
        var headers: [String: String] = [:]

        static func json(status: Int, _ text: String, headers: [String: String] = [:]) -> Exchange {
            Exchange(status: status, body: Data(text.utf8), failure: false, headers: headers)
        }

        static let failure = Exchange(status: 0, body: Data(), failure: true)
    }

    struct Record: Sendable {
        var method: String
        var url: String
        var headers: [String: String]
        var body: Data
        var cachePolicy: URLRequest.CachePolicy
        var timeout: TimeInterval = 0

        func header(_ name: String) -> String? {
            headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    private final class Queue: @unchecked Sendable {
        let lock = NSLock()
        var pending: [Exchange] = []
        var seen: [Record] = []
    }

    private static let queue = Queue()

    static func reset() {
        queue.lock.lock()
        queue.pending.removeAll()
        queue.seen.removeAll()
        queue.lock.unlock()
    }

    static func enqueue(_ exchanges: Exchange...) {
        queue.lock.lock()
        queue.pending.append(contentsOf: exchanges)
        queue.lock.unlock()
    }

    static func recorded() -> [Record] {
        queue.lock.lock()
        defer { queue.lock.unlock() }
        return queue.seen
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let record = Record(
            method: request.httpMethod ?? "GET",
            url: request.url?.absoluteString ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.body(of: request),
            cachePolicy: request.cachePolicy,
            timeout: request.timeoutInterval
        )
        let exchange: Exchange? = {
            let queue = ScriptedHTTP.queue
            queue.lock.lock()
            defer { queue.lock.unlock() }
            queue.seen.append(record)
            guard !queue.pending.isEmpty else { return nil }
            return queue.pending.removeFirst()
        }()
        guard let exchange else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        if exchange.failure {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: exchange.status,
                httpVersion: "HTTP/1.1",
                headerFields: exchange.headers.merging(["Content-Type": "application/json"]) { mine, _ in mine }
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: exchange.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let address = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return stream.read(address, maxLength: 4096)
            }
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
