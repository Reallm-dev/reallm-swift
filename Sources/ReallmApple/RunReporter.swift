//
//  RunReporter.swift
//  ReallmApple
//

import Foundation
@_spi(ReallmApple) import Reallm

/// Reallm's `Tool`, by a name that can't be confused with Apple's (this file doesn't import Apple's framework).
typealias ReallmTool = Tool

/// Sends run reports to the Reallm console's Logs and Usage.
///
/// Reports wait in a small file in Application Support (at most 500, none older than
/// 7 days, the oldest dropped first) and go in batches of 50, one batch at a time, after
/// each run and whenever the app next uses `ReallmApple`. A batch the server took, or
/// refused for good, leaves the queue; one that hit a network error, a 5xx, a 429 or a
/// 401 waits for next time. Nothing here ever throws into a chat.
final class RunReporter: Sendable {
    static let shared = RunReporter(
        file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            .map { $0.appendingPathComponent("Reallm", isDirectory: true).appendingPathComponent("run-reports.json") },
        isConfigured: { ReallmAPI.isConfigured },
        post: { try await ReallmAPI.post("chat/reports", body: $0) }
    )

    static let maxQueued = 500
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    static let batchSize = 50

    private let file: URL?
    private let isConfigured: @Sendable () -> Bool
    private let post: @Sendable (Data) async throws -> (status: Int, body: Data)
    private let state = Locked(true)
    private let sending = Locked(false)
    /// Reads and writes of the queue file, one at a time.
    private let queueLock = NSLock()

    init(
        file: URL?, isConfigured: @escaping @Sendable () -> Bool,
        post: @escaping @Sendable (Data) async throws -> (status: Int, body: Data)
    ) {
        self.file = file
        self.isConfigured = isConfigured
        self.post = post
    }

    var isEnabled: Bool {
        get { state.value }
        set {
            state.value = newValue
            if !newValue { write([]) }
        }
    }

    /// Queues a report and starts sending. Without `Reallm.configure`, or with reports off, it's dropped.
    func submit(_ report: RunReport) {
        guard isEnabled, isConfigured() else { return }
        queueLock.lock()
        var queue = read()
        queue.append(report)
        write(Self.trimmed(queue, now: Date()))
        queueLock.unlock()
        sendSoon()
    }

    /// Sends what's queued, in the background, unless a send is already running.
    func sendSoon() {
        guard isEnabled, isConfigured() else { return }
        let start = sending.update { running -> Bool in
            if running { return false }
            running = true
            return true
        }
        guard start else { return }
        // Not .background: iOS may hold background-priority work off the network for a long time.
        Task.detached(priority: .utility) { [self] in
            await sendAll()
            sending.value = false
        }
    }

    /// Sends batch after batch until the queue is empty or a batch has to wait.
    func sendAll() async {
        while isEnabled {
            let batch = queueLock.withLock { Array(Self.trimmed(read(), now: Date()).prefix(Self.batchSize)) }
            guard !batch.isEmpty, let body = try? Self.encoder.encode(["reports": batch]) else { return }
            let status: Int
            do {
                status = try await post(body).status
            } catch {
                return  // No connection, or no entree token yet: next time.
            }
            if status == 401 || status == 429 || status >= 500 || status == 0 { return }
            // Taken, or refused for good: either way these leave the queue.
            let sent = Set(batch.map(\.id))
            queueLock.withLock { write(read().filter { !sent.contains($0.id) }) }
        }
    }

    /// What's queued, for tests.
    var queued: [RunReport] {
        queueLock.lock()
        defer { queueLock.unlock() }
        return read()
    }

    static func trimmed(_ queue: [RunReport], now: Date) -> [RunReport] {
        let fresh = queue.filter { now.timeIntervalSince($0.created) < maxAge }
        return Array(fresh.suffix(maxQueued))
    }

    private func read() -> [RunReport] {
        guard let file, let data = try? Data(contentsOf: file) else { return [] }
        return (try? Self.decoder.decode([RunReport].self, from: data)) ?? []
    }

    private func write(_ queue: [RunReport]) {
        guard let file else { return }
        if queue.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard let data = try? Self.encoder.encode(queue) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic])
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// What one request to Apple's model did, gathered as it runs and reported when it ends.
/// Never the messages: only which model, how it ended, timings, counts and tokens.
final class RunRecord: @unchecked Sendable {
    enum Outcome: String, Sendable {
        case ok, error, cancelled, unavailable
    }

    private let lock = NSLock()
    let id = UUID()
    let model: AppleModel.Kind
    let stream: Bool
    let created = Date()
    private let start = DispatchTime.now()
    private var firstOutputMs: Int?
    private var finished = false
    private var unavailableReason: AppleUnavailableReason?
    private var _toolCalls = 0
    private var _toolRounds = 0
    private var _tokens: (input: Int?, cached: Int?, output: Int?, reasoning: Int?) = (nil, nil, nil, nil)
    private var _reasoningLevel: String?
    private var _blockedBy: String?

    private let reporter: RunReporter

    init(model: AppleModel.Kind, stream: Bool, reporter: RunReporter = .shared) {
        self.model = model
        self.stream = stream
        self.reporter = reporter
    }

    var toolCalls: Int {
        get { locked { _toolCalls } }
        set { locked { _toolCalls = newValue } }
    }

    var toolRounds: Int {
        get { locked { _toolRounds } }
        set { locked { _toolRounds = newValue } }
    }

    var reasoningLevel: String? {
        get { locked { _reasoningLevel } }
        set { locked { _reasoningLevel = newValue } }
    }

    /// What blocked the reply (`guardrail_violation` or `refusal`), which the app only sees as
    /// `ReallmError.blocked`.
    var blockedBy: String? {
        get { locked { _blockedBy } }
        set { locked { _blockedBy = newValue } }
    }

    #if canImport(FoundationModels) && !os(tvOS)
    @available(iOS 26.4, macOS 26.4, visionOS 26.4, watchOS 27.0, *)
    var tokens: AppleRun.Usage {
        get { locked { AppleRun.Usage(input: _tokens.input ?? 0, cached: _tokens.cached, output: _tokens.output ?? 0, reasoning: _tokens.reasoning) } }
        set { locked { _tokens = (newValue.input, newValue.cached, newValue.output, newValue.reasoning) } }
    }
    #endif

    func firstOutput() {
        locked {
            if firstOutputMs == nil { firstOutputMs = Self.milliseconds(since: start) }
        }
    }

    func unavailable(_ reason: AppleUnavailableReason) {
        locked { unavailableReason = reason }
    }

    func finish(outcome: Outcome) {
        finish(outcome: outcome, code: "")
    }

    func finish(error: Error) {
        if let reason = locked({ unavailableReason }) {
            finish(outcome: .unavailable, code: reason.code)
            return
        }
        let underlying = (error as? ChatInterrupted)?.underlying ?? error
        if underlying is CancellationError {
            finish(outcome: .cancelled, code: "")
            return
        }
        switch underlying as? ReallmError {
        case .unsupportedByAppleModel?:
            // The developer's mistake, not the person's situation: not reported.
            locked { finished = true }
        case .appleModelUnavailable(let reason)?:
            finish(outcome: .unavailable, code: reason.code)
        case .replyFailed(let code, _)?:
            finish(outcome: .error, code: code ?? "apple_error")
        case .toolRoundsExceeded?:
            finish(outcome: .error, code: "tool_rounds_exceeded")
        case .blocked?:
            finish(outcome: .error, code: blockedBy ?? "guardrail_violation")
        default:
            finish(outcome: .error, code: "apple_error")
        }
    }

    private func finish(outcome: Outcome, code: String) {
        let report: RunReport? = locked {
            guard !finished else { return nil }
            finished = true
            return RunReport(
                id: id, created: created, model: model.reportName, stream: stream, outcome: outcome.rawValue,
                errorCode: code, durationMs: Self.milliseconds(since: start), firstOutputMs: firstOutputMs,
                inputTokens: _tokens.input, cachedTokens: _tokens.cached, outputTokens: _tokens.output,
                reasoningTokens: _tokens.reasoning
            )
        }
        if let report { reporter.submit(report) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func milliseconds(since start: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }
}

extension AppleModel.Kind {
    /// How run reports and the console name the model.
    var reportName: String {
        switch self {
        case .onDevice: "apple-on-device"
        case .privateCloud: "apple-private-cloud"
        }
    }
}

/// One run report, as `POST /v1/chat/reports` takes it.
struct RunReport: Codable, Sendable, Equatable {
    let id: UUID
    let created: Date
    let model: String
    let stream: Bool
    let outcome: String
    let errorCode: String
    let durationMs: Int
    let firstOutputMs: Int?
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let reasoningTokens: Int?
}

/// A value behind a lock.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    func update<T>(_ change: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return change(&stored)
    }
}
