import Foundation
import Testing
@_spi(ReallmApple) @testable import Reallm
@testable import ReallmApple

/// A fake Reallm API that answers with the statuses it's given, in order.
final class FakeReportsAPI: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [Int]
    private(set) var bodies: [[String: Any]] = []
    var failWithNetworkError = false

    init(statuses: [Int]) { self.statuses = statuses }

    func post(_ body: Data) async throws -> (status: Int, body: Data) {
        try lock.withLock {
            if failWithNetworkError { throw URLError(.notConnectedToInternet) }
            bodies.append((try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
            return (statuses.isEmpty ? 200 : statuses.removeFirst(), Data())
        }
    }

    var sentCount: Int { lock.withLock { bodies.count } }
}

struct RunReporterTests {
    func reporter(_ api: FakeReportsAPI, configured: Bool = true) -> RunReporter {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("reallm-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("run-reports.json")
        return RunReporter(file: file, isConfigured: { configured }, post: { try await api.post($0) })
    }

    func report(created: Date = Date(), outcome: String = "ok") -> RunReport {
        RunReport(
            id: UUID(), created: created, model: "apple-on-device", stream: false, outcome: outcome, errorCode: "",
            durationMs: 900, firstOutputMs: 200, inputTokens: 50, cachedTokens: nil, outputTokens: 7, reasoningTokens: nil
        )
    }

    /// Waits for the background send to settle.
    func settle(_ reporter: RunReporter, until done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test func aReportIsSentInTheServersShape() async throws {
        let api = FakeReportsAPI(statuses: [200])
        let reporter = reporter(api)
        reporter.submit(report())
        await settle(reporter) { api.sentCount == 1 && reporter.queued.isEmpty }
        let sent = try #require((api.bodies.first?["reports"] as? [[String: Any]])?.first)
        #expect(sent["model"] as? String == "apple-on-device")
        #expect(sent["duration_ms"] as? Int == 900)
        #expect(sent["first_output_ms"] as? Int == 200)
        #expect(sent["input_tokens"] as? Int == 50)
        #expect(sent["cached_tokens"] == nil)
        #expect((sent["created"] as? String)?.hasSuffix("Z") == true)
        #expect(Set(sent.keys).isSubset(of: [
            "id", "created", "model", "stream", "outcome", "error_code", "duration_ms", "first_output_ms",
            "input_tokens", "cached_tokens", "output_tokens", "reasoning_tokens",
        ]))
        #expect(reporter.queued.isEmpty)
    }

    @Test func networkErrorsAndServerTroubleKeepTheQueue() async {
        let api = FakeReportsAPI(statuses: [])
        api.failWithNetworkError = true
        let reporter = reporter(api)
        reporter.submit(report())
        await reporter.sendAll()
        #expect(reporter.queued.count == 1)

        let busy = FakeReportsAPI(statuses: [503, 429, 401])
        let other = self.reporter(busy)
        other.submit(report())
        await settle(other) { busy.sentCount >= 1 }
        await other.sendAll()
        await other.sendAll()
        #expect(other.queued.count == 1)
    }

    @Test func aRefusedBatchLeavesTheQueue() async {
        let api = FakeReportsAPI(statuses: [400])
        let reporter = reporter(api)
        reporter.submit(report())
        await settle(reporter) { api.sentCount == 1 && reporter.queued.isEmpty }
        #expect(reporter.queued.isEmpty)
    }

    @Test func theQueueKeepsTheNewest500AndNothingOlderThanAWeek() {
        let now = Date()
        let old = report(created: now.addingTimeInterval(-8 * 24 * 60 * 60))
        let queue = [old] + (0..<520).map { _ in report(created: now) }
        let trimmed = RunReporter.trimmed(queue, now: now)
        #expect(trimmed.count == 500)
        #expect(!trimmed.contains(old))
        #expect(trimmed.last == queue.last)
    }

    @Test func withoutConfigureNothingIsQueued() {
        let api = FakeReportsAPI(statuses: [])
        let reporter = reporter(api, configured: false)
        reporter.submit(report())
        #expect(reporter.queued.isEmpty)
    }

    @Test func turningReportsOffDropsTheQueue() async {
        let api = FakeReportsAPI(statuses: [])
        api.failWithNetworkError = true
        let reporter = reporter(api)
        reporter.submit(report())
        #expect(reporter.queued.count == 1)
        reporter.isEnabled = false
        #expect(reporter.queued.isEmpty)
        reporter.submit(report())
        #expect(reporter.queued.isEmpty)
    }

    @Test func aRunRecordReportsHowItEnded() async {
        let api = FakeReportsAPI(statuses: [])
        api.failWithNetworkError = true
        let reporter = reporter(api)

        let unavailable = RunRecord(model: .privateCloud, stream: false, reporter: reporter)
        unavailable.unavailable(.limitReached(resetsAt: nil))
        unavailable.finish(error: ReallmError.appleModelUnavailable(.limitReached(resetsAt: nil)))
        let failed = RunRecord(model: .onDevice, stream: true, reporter: reporter)
        failed.finish(error: ReallmError.replyFailed(code: "timeout", message: "x"))
        let refused = RunRecord(model: .onDevice, stream: true, reporter: reporter)
        refused.blockedBy = "refusal"
        refused.finish(error: ChatInterrupted(messages: [], underlying: ReallmError.blocked))
        let cancelled = RunRecord(model: .onDevice, stream: true, reporter: reporter)
        cancelled.finish(error: CancellationError())
        let mistake = RunRecord(model: .onDevice, stream: true, reporter: reporter)
        mistake.finish(error: ReallmError.unsupportedByAppleModel("forcing a tool call"))
        let ok = RunRecord(model: .onDevice, stream: false, reporter: reporter)
        ok.finish(outcome: .ok)
        ok.finish(outcome: .ok)  // once only

        let queued = reporter.queued
        #expect(queued.map(\.outcome) == ["unavailable", "error", "error", "cancelled", "ok"])
        #expect(queued.map(\.errorCode) == ["limit_reached", "timeout", "refusal", "", ""])
        #expect(queued[0].model == "apple-private-cloud")
    }
}
