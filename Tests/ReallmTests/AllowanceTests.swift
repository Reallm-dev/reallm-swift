import Foundation
import Testing
@testable import Reallm

/// Allowances: who each request is for, the two refusals, and the numbers the app reads from
/// `GET /v1/allowances` and from each chat response's `Reallm-Allowances`.
extension ScriptedHTTPTests {
    @Suite(.serialized) struct AllowanceTests {
        @Test func chatRequestsSayWhoAndWhichPlan() async throws {
            ScriptedHTTP.reset()
            defer { Reallm.userID = nil; Reallm.plan = nil }
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                plainReply(), plainReply(), plainReply()
            )
            let core = makeCore()

            Reallm.userID = "user-42"
            Reallm.plan = "pro"
            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)
            Reallm.userID = nil
            Reallm.plan = nil
            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)
            Reallm.userID = ""
            Reallm.plan = ""
            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)

            let seen = ScriptedHTTP.recorded()
            #expect(seen.count == 4)
            // The entree token isn't tied to who's using the app.
            #expect(seen[0].header("Reallm-User-Id") == nil)
            #expect(seen[1].header("Reallm-User-Id") == "user-42")
            #expect(seen[1].header("Reallm-Plan") == "pro")
            for signedOut in seen[2...] {
                #expect(signedOut.header("Reallm-User-Id") == nil)
                #expect(signedOut.header("Reallm-Plan") == nil)
            }
            #expect(Reallm.userID == nil)
        }

        @Test func firebaseIsNotThereInTheseTests() {
            #expect(FirebaseUser.uid() == nil)
            #expect(Identity.current() == Identity.Who(userID: nil, plan: nil))
        }

        @Test func firebasesSignedInUserIsPickedUpButNotAnAnonymousOne() {
            defer {
                TestFirebaseApp.configured = false
                TestFirebaseAuth.user = nil
            }
            func uid() -> String? {
                FirebaseUser.uid(appClass: "ReallmTestFirebaseApp", authClass: "ReallmTestFirebaseAuth")
            }

            TestFirebaseAuth.user = TestFirebaseUser(uid: "fb-1", isAnonymous: false)
            // Before Firebase is configured, Auth is never touched.
            #expect(uid() == nil)
            #expect(TestFirebaseAuth.asked == 0)
            TestFirebaseApp.configured = true
            #expect(uid() == "fb-1")
            TestFirebaseAuth.user = TestFirebaseUser(uid: "anon-1", isAnonymous: true)
            #expect(uid() == nil)
            TestFirebaseAuth.user = nil
            #expect(uid() == nil)
            #expect(FirebaseUser.uid(appClass: "ReallmTestFirebaseApp", authClass: "NoSuchClass") == nil)
        }

        @Test func aUsedUpAllowanceSaysWhichAndWhenItResets() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 429, """
                    {"error":"allowance_used_up","detail":"This user has used the 20 messages Daily messages gives a day",\
                    "allowance":"daily-messages","resets_at":"2026-11-16T09:41:00.123456+00:00"}
                    """, headers: ["Retry-After": "3600"]),
                .json(status: 429, """
                    {"error":"allowance_used_up","detail":"This device has used the 5 messages Trial gives in total",\
                    "allowance":"trial","resets_at":null}
                    """),
                .json(status: 403, #"{"error":"sign_in_required","detail":"Sign in to use Readings","allowance":"readings"}"#)
            )
            let core = makeCore()
            let chat = Chat(messages: [.user("Hi")], model: "m")
            let resetsAt = try #require(ISO8601.date(from: "2026-11-16T09:41:00.123456+00:00"))
            #expect(abs(resetsAt.timeIntervalSince1970 - 1_794_822_060.123) < 0.001)

            await #expect(throws: ReallmError.allowanceUsedUp(allowance: "daily-messages", resetsAt: resetsAt)) {
                try await Bridge.shared.invoke(chat, core: core)
            }
            await #expect(throws: ReallmError.allowanceUsedUp(allowance: "trial", resetsAt: nil)) {
                try await Bridge.shared.invoke(chat, core: core)
            }
            await #expect(throws: ReallmError.signInRequired(allowance: "readings")) {
                try await Bridge.shared.invoke(chat, core: core)
            }

            // The store learns of both, even without numbers for them yet.
            #expect(core.allowances.entry("daily-messages").refusal == .usedUp(resetsAt: resetsAt))
            #expect(core.allowances.entry("readings").refusal == .signInRequired)
            #expect(ReallmError.allowanceUsedUp(allowance: "trial", resetsAt: nil).localizedDescription
                == "The allowance trial is used up.")
            #expect(ReallmError.signInRequired(allowance: "readings").localizedDescription == "Sign in to use readings.")
            // Without the allowance named, it stays a plain rejection.
            #expect(ReallmError.rejected(status: 429, body: Data(#"{"error":"allowance_used_up"}"#.utf8))
                == .rejected(status: 429, code: "allowance_used_up", message: nil))
        }

        @Test func theEndpointListsEachAllowanceByItsSlug() async throws {
            ScriptedHTTP.reset()
            defer { Reallm.userID = nil; Reallm.plan = nil }
            Reallm.userID = "user-42"
            Reallm.plan = "pro"
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), allowancesJSON(remaining: 7))
            let core = makeCore()

            let all = try await AllowanceStore.fetch(core: core)

            let request = try #require(ScriptedHTTP.recorded().last)
            #expect(request.method == "GET")
            #expect(request.url == "http://127.0.0.1:8000/v1/allowances")
            #expect(request.header("Reallm-Entree-Token") == "entree-1")
            #expect(request.header("Reallm-User-Id") == "user-42")
            #expect(request.header("Reallm-Plan") == "pro")
            #expect(all.keys.sorted() == ["daily-messages", "readings", "tokens"])
            let daily = try #require(all["daily-messages"])
            #expect(daily.unit == .messages)
            #expect(daily.used == 13)
            #expect(daily.total == 20)
            #expect(daily.remaining == 7)
            #expect(daily.resetsAt == ISO8601.date(from: "2026-11-16T09:41:00+00:00"))
            #expect(daily.prompts == nil)
            #expect(!daily.signInRequired)
            let tokens = try #require(all["tokens"])
            #expect(tokens.unit == .tokens)
            #expect(tokens.total == nil)
            #expect(tokens.remaining == nil)
            #expect(tokens.resetsAt == nil)
            let readings = try #require(all["readings"])
            #expect(readings.prompts == ["tarot-reading"])
            #expect(readings.signInRequired)
            #expect(core.allowances.isLoaded)
            #expect(core.allowances.entry("daily-messages").status == daily)
        }

        @Test func aRefusedReadIsARejection() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                .json(status: 400, #"{"error":"invalid_request","detail":"Reallm-User-Id must be 1 to 128 printable characters"}"#)
            )

            await #expect(throws: ReallmError.rejected(
                status: 400, code: "invalid_request", message: "Reallm-User-Id must be 1 to 128 printable characters"
            )) {
                try await AllowanceStore.fetch(core: makeCore())
            }
        }

        @Test func eachChatResponseUpdatesTheNumbers() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                allowancesJSON(remaining: 7),
                plainReply(headers: ["Reallm-Allowances": """
                    [{"allowance":"daily-messages","unit":"messages","used":14,"total":20,"remaining":6,"resets_at":"2026-11-16T09:41:00+00:00"},\
                    {"allowance":"readings","unit":"messages","used":1,"total":3,"remaining":2,"resets_at":null}]
                    """]),
                // Counted, then failed: the server may give the message back.
                .json(status: 200, #"{"error":{"code":502,"message":"Provider returned error"}}"#,
                      headers: ["Reallm-Allowances": #"[{"allowance":"daily-messages","unit":"messages","used":15,"total":20,"remaining":5,"resets_at":null}]"#])
            )
            let core = makeCore()
            let changes = Changes()
            core.allowances.addListener { changes.append($0) }
            _ = try await AllowanceStore.fetch(core: core)

            _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)

            #expect(core.allowances.entry("daily-messages").status?.remaining == 6)
            #expect(core.allowances.entry("daily-messages").status?.used == 14)
            let readings = try #require(core.allowances.entry("readings").status)
            #expect(readings.remaining == 2)
            // The header has no Prompts or sign-in flag: what was known is kept, and a counted
            // message means it applied.
            #expect(readings.prompts == ["tarot-reading"])
            #expect(!readings.signInRequired)
            #expect(core.allowances.entry("tokens").status?.unit == .tokens)
            // Messages only: the header's numbers are final, so nothing is read again.
            #expect(!changes.all.contains { if case .stale = $0 { true } else { false } })

            await #expect(throws: ReallmError.replyFailed(code: "502", message: "Provider returned error")) {
                try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)
            }
            // Counted, then failed: the server may give the message back, so read again.
            #expect(changes.all.last == .stale(after: 0))
        }

        @Test func aNewPersonOrPlanForgetsTheNumbersAndDropsLateReplies() async throws {
            defer { Reallm.userID = nil }
            let store = AllowanceStore()
            let daily = AllowanceStatus(allowance: "daily-messages", unit: .messages, used: 1, total: 20,
                                        remaining: 19, resetsAt: nil)
            let first = store.noteIdentity(.init(userID: "a", plan: nil))
            store.applySnapshot([daily], ticket: first)
            #expect(store.entry("daily-messages").status == daily)

            let second = store.noteIdentity(.init(userID: "b", plan: nil))
            #expect(second.generation != first.generation)
            #expect(store.entry("daily-messages") == .init(status: nil, refusal: nil, loaded: false))
            // A read that began for the earlier person lands too late.
            store.applySnapshot([daily], ticket: first)
            store.applyHeader([daily], ticket: first)
            #expect(store.entry("daily-messages").status == nil)

            // A header newer than a read in flight wins over that read.
            var newer = daily
            newer.remaining = 18
            store.applyHeader([newer], ticket: second)
            store.applySnapshot([daily], ticket: second)
            #expect(store.entry("daily-messages").status?.remaining == 18)
            #expect(store.isLoaded)
        }

        @Test func anAllowanceLoadsWhenReadAndFollowsChat() async throws {
            guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
            try await AllowanceScenarios().loadsWhenReadAndFollowsChat()
        }

        @Test func anAllowanceRefreshesWhenTheUserChanges() async throws {
            guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
            try await AllowanceScenarios().refreshesWhenTheUserChanges()
        }

        @Test func aReplyThatCountedTokensIsReadAgainOnceItEnds() async throws {
            guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
            try await AllowanceScenarios().rereadsOnceATokenReplyEnds()
        }

        @Test func aUsedUpAllowanceClearsWhenItsWindowEnds() async throws {
            guard #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) else { return }
            try await AllowanceScenarios().rereadsWhenTheWindowEnds()
        }
    }
}

@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
@MainActor
private struct AllowanceScenarios {
    func loadsWhenReadAndFollowsChat() async throws {
        ScriptedHTTP.reset()
        let core = makeCore()
        let registry = AllowanceRegistry(store: core.allowances) { _ = try await AllowanceStore.fetch(core: core) }

        let allowance = registry.allowance("daily-messages")
        #expect(registry.allowance("daily-messages") === allowance)
        // Creating one sends nothing.
        #expect(ScriptedHTTP.recorded().isEmpty)
        #expect(registry.loading == nil)

        ScriptedHTTP.enqueue(
            entreeJSON(token: "entree-1", lifetime: 60),
            allowancesJSON(remaining: 7),
            plainReply(headers: ["Reallm-Allowances": #"[{"allowance":"daily-messages","unit":"messages","used":14,"total":20,"remaining":6,"resets_at":null}]"#]),
            .json(status: 429, #"{"error":"allowance_used_up","detail":"…","allowance":"daily-messages","resets_at":"2026-11-16T09:41:00+00:00"}"#)
        )
        #expect(allowance.remaining == nil)
        #expect(!allowance.isLoaded)
        try await registry.loading?.value
        #expect(allowance.isLoaded)
        #expect(allowance.remaining == 7)
        #expect(allowance.total == 20)
        #expect(allowance.used == 13)
        #expect(allowance.unit == .messages)
        #expect(!allowance.isUsedUp)
        // One read serves every slug; one the server doesn't list reads as no limit.
        let off = registry.allowance("not-listed")
        #expect(off.isLoaded)
        #expect(off.total == nil)
        #expect(ScriptedHTTP.recorded().count == 2)

        _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)
        try await eventually { allowance.remaining == 6 }
        #expect(allowance.used == 14)

        await #expect(throws: ReallmError.allowanceUsedUp(
            allowance: "daily-messages", resetsAt: ISO8601.date(from: "2026-11-16T09:41:00+00:00")
        )) {
            try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)
        }
        try await eventually { allowance.isUsedUp }
        #expect(allowance.remaining == 0)
        #expect(allowance.used == 20)
        #expect(allowance.resetsAt == ISO8601.date(from: "2026-11-16T09:41:00+00:00"))
    }

    func refreshesWhenTheUserChanges() async throws {
        ScriptedHTTP.reset()
        defer { Reallm.userID = nil }
        let core = makeCore()
        let registry = AllowanceRegistry(store: core.allowances) { _ = try await AllowanceStore.fetch(core: core) }
        ScriptedHTTP.enqueue(
            entreeJSON(token: "entree-1", lifetime: 60),
            allowancesJSON(remaining: 7),
            allowancesJSON(remaining: 20)
        )
        let allowance = registry.allowance("daily-messages")
        _ = allowance.remaining
        try await registry.loading?.value
        #expect(allowance.remaining == 7)

        Reallm.userID = "someone-else"
        try await eventually { allowance.remaining == 20 }

        let reread = try #require(ScriptedHTTP.recorded().last)
        #expect(reread.url == "http://127.0.0.1:8000/v1/allowances")
        #expect(reread.header("Reallm-User-Id") == "someone-else")
    }

    func rereadsOnceATokenReplyEnds() async throws {
        ScriptedHTTP.reset()
        let core = makeCore()
        let clock = ManualClock(at("2026-11-16T09:00:00+00:00"))
        let registry = AllowanceRegistry(store: core.allowances, now: { clock.now }, sleep: { try await clock.sleep($0) }) {
            _ = try await AllowanceStore.fetch(core: core)
        }
        ScriptedHTTP.enqueue(
            entreeJSON(token: "entree-1", lifetime: 60),
            allowancesJSON(remaining: 7, tokensUsed: 0),
            // The server adds the reply's 8 tokens only as the request ends, after this header.
            plainReply(headers: ["Reallm-Allowances": #"[{"allowance":"tokens","unit":"tokens","used":0,"total":1000,"remaining":1000,"resets_at":null}]"#]),
            allowancesJSON(remaining: 7, tokensUsed: 8)
        )
        let tokens = registry.allowance("tokens")
        _ = tokens.used
        try await registry.loading?.value
        #expect(tokens.used == 0)
        #expect(tokens.total == 1000)

        _ = try await Bridge.shared.invoke(Chat(messages: [.user("Hi")], model: "m"), core: core)

        try await eventually { tokens.used == 8 }
        #expect(tokens.remaining == 992)
        let seen = ScriptedHTTP.recorded()
        #expect(seen.map(\.url).suffix(2) == [
            "http://127.0.0.1:8000/v1/chat/completions", "http://127.0.0.1:8000/v1/allowances",
        ])
        #expect(seen.count == 4)
    }

    func rereadsWhenTheWindowEnds() async throws {
        ScriptedHTTP.reset()
        defer { Reallm.userID = nil }
        let core = makeCore()
        let clock = ManualClock(at("2026-11-16T09:00:00+00:00"))
        let registry = AllowanceRegistry(store: core.allowances, now: { clock.now }, sleep: { try await clock.sleep($0) }) {
            _ = try await AllowanceStore.fetch(core: core)
        }
        ScriptedHTTP.enqueue(entreeJSON(token: "entree-1", lifetime: 60), allowancesJSON(remaining: 0))
        _ = try await AllowanceStore.fetch(core: core)
        let allowance = registry.allowance("daily-messages")
        try await Task.sleep(nanoseconds: 20_000_000)
        // Nothing has been read from it yet, so nothing waits.
        #expect(clock.waits.isEmpty)

        #expect(allowance.isUsedUp)
        // Watched: one re-read waits for 09:41:00, plus a second's margin.
        try await eventually { clock.pending == 1 }
        #expect(clock.waits == [2461])

        ScriptedHTTP.enqueue(allowancesJSON(remaining: 20, resetsAt: nil))
        clock.now = at("2026-11-16T09:41:01+00:00")
        clock.fireAll()
        try await eventually { !allowance.isUsedUp }
        #expect(allowance.remaining == 20)
        #expect(allowance.resetsAt == nil)
        #expect(ScriptedHTTP.recorded().last?.url == "http://127.0.0.1:8000/v1/allowances")
        // No window is running, so nothing waits.
        #expect(clock.pending == 0)

        // A wait for the next window ends when the person changes.
        ScriptedHTTP.enqueue(
            allowancesJSON(remaining: 0, resetsAt: "2026-11-16T10:41:00+00:00"),
            allowancesJSON(remaining: 20, resetsAt: nil)
        )
        try await allowance.refresh()
        try await eventually { clock.pending == 1 }
        #expect(clock.waits.last == 3600)
        Reallm.userID = "someone-else"
        try await eventually { clock.cancelled == 1 }
        try await eventually { allowance.remaining == 20 }
        #expect(clock.pending == 0)
        #expect(clock.waits.count == 2)
    }

    /// Waits up to two seconds for what a chat response or a notification set off.
    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(condition())
    }
}

private func makeCore() -> ReallmCore {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ScriptedHTTP.self]
    configuration.urlCache = nil
    return ReallmCore(
        appKey: "proj-key",
        baseURL: URL(string: "http://127.0.0.1:8000")!,
        session: URLSession(configuration: configuration),
        appAttest: FakeAppAttest(isSupported: false),
        keyStore: MemoryKeyStore(),
        developerToken: "dev-token",
        allowances: AllowanceStore()
    )
}

private func plainReply(headers: [String: String] = [:]) -> ScriptedHTTP.Exchange {
    .json(status: 200, """
        {"id":"chatcmpl-1","object":"chat.completion","created":1,"model":"m",\
        "choices":[{"index":0,"message":{"role":"assistant","content":"OK"},"finish_reason":"stop"}],\
        "usage":{"prompt_tokens":3,"completion_tokens":5,"total_tokens":8}}
        """, headers: headers)
}

private func allowancesJSON(
    remaining: Int, resetsAt: String? = "2026-11-16T09:41:00+00:00", tokensUsed: Int? = nil
) -> ScriptedHTTP.Exchange {
    let resets = resetsAt.map { "\"\($0)\"" } ?? "null"
    let tokens = tokensUsed.map { #""used":\#($0),"total":1000,"remaining":\#(1000 - $0)"# }
        ?? #""used":0,"total":null,"remaining":null"#
    return .json(status: 200, """
        {"allowances":[\
        {"allowance":"daily-messages","unit":"messages","used":\(20 - remaining),"total":20,"remaining":\(remaining),\
        "resets_at":\(resets),"prompts":null,"sign_in_required":false},\
        {"allowance":"tokens","unit":"tokens",\(tokens),"resets_at":null,\
        "prompts":null,"sign_in_required":false},\
        {"allowance":"readings","unit":"messages","used":0,"total":3,"remaining":3,"resets_at":null,\
        "prompts":["tarot-reading"],"sign_in_required":true},\
        {"allowance":"later","unit":"minutes","used":0,"total":1,"remaining":1,"resets_at":null}\
        ]}
        """)
}

private func at(_ stamp: String) -> Date {
    ISO8601.date(from: stamp)!
}

/// A clock the test moves by hand, whose sleeps last until `fireAll()` or until cancelled.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var waiting: [Int: CheckedContinuation<Void, any Error>] = [:]
    private var cancelledIDs: Set<Int> = []
    private var lastID = 0
    private var requested: [TimeInterval] = []
    private var cancelledCount = 0

    init(_ now: Date) {
        current = now
    }

    var now: Date {
        get { locked { current } }
        set { locked { current = newValue } }
    }

    /// How long each sleep asked for.
    var waits: [TimeInterval] { locked { requested } }
    /// Sleeps still waiting.
    var pending: Int { locked { waiting.count } }
    var cancelled: Int { locked { cancelledCount } }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = locked { () -> Int in
            lastID += 1
            requested.append(seconds)
            return lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let gone = locked { () -> Bool in
                    if cancelledIDs.contains(id) { return true }
                    waiting[id] = continuation
                    return false
                }
                if gone { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = locked { () -> CheckedContinuation<Void, any Error>? in
                cancelledIDs.insert(id)
                cancelledCount += 1
                return waiting.removeValue(forKey: id)
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func fireAll() {
        let all = locked { () -> [CheckedContinuation<Void, any Error>] in
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        for continuation in all { continuation.resume() }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

private final class Changes: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [AllowanceStore.Change] = []

    func append(_ change: AllowanceStore.Change) {
        lock.lock()
        seen.append(change)
        lock.unlock()
    }

    var all: [AllowanceStore.Change] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

// Firebase as the Objective-C runtime sees it, under names of their own so the real lookup
// still finds nothing.

@objc(ReallmTestFirebaseApp)
final class TestFirebaseApp: NSObject {
    nonisolated(unsafe) static var configured = false
    @objc static func isDefaultAppConfigured() -> Bool { configured }
}

@objc(ReallmTestFirebaseAuth)
final class TestFirebaseAuth: NSObject {
    nonisolated(unsafe) static var user: TestFirebaseUser?
    nonisolated(unsafe) static var asked = 0
    @objc static func auth() -> TestFirebaseAuth {
        asked += 1
        return TestFirebaseAuth()
    }
    @objc var currentUser: TestFirebaseUser? { Self.user }
}

@objc(ReallmTestFirebaseUser)
final class TestFirebaseUser: NSObject {
    @objc let uid: String
    @objc let isAnonymous: Bool

    init(uid: String, isAnonymous: Bool) {
        self.uid = uid
        self.isAnonymous = isAnonymous
    }
}
