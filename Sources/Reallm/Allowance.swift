//
//  Allowance.swift
//  Reallm
//

#if canImport(Observation)
import Foundation
import Observation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension Reallm {
    /// One of the project's allowances, kept up to date for a SwiftUI view to watch.
    ///
    /// ```swift
    /// let allowance = Reallm.allowance("daily-messages")
    /// Text("\(allowance.remaining ?? 0) of \(allowance.total ?? 0) left")
    /// ```
    ///
    /// The same slug gives the same object every time.
    @available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
    @MainActor
    public static func allowance(_ slug: String) -> Allowance {
        AllowanceRegistry.shared.allowance(slug)
    }
}

/// Where one allowance stands for the person using the app, for a SwiftUI view to watch: how
/// much is left, the total, and when it resets. Get one with `Reallm.allowance(_:)`.
///
/// Creating one sends nothing. It reads `GET /v1/allowances` the first time one of its
/// properties is read, again when `Reallm.userID` or `Reallm.plan` changes (or Firebase Auth's
/// user signs in or out) and when the app comes to the foreground, and it takes the new
/// numbers from every chat response. It never counts on its own: the server does.
///
/// Until it has loaded, `remaining` and `total` are nil. An allowance the server doesn't list
/// (off, or not made yet) reads as no limit once loaded.
@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
@MainActor @Observable
public final class Allowance {
    /// The allowance's slug, as the console shows it.
    public let slug: String

    /// How much is left in the current window, never below 0. Nil until loaded, and for no limit.
    public var remaining: Int? { watch(); return state.remaining }
    /// How much the window allows: the person's plan's amount, else the allowance's own.
    /// Nil until loaded, and when their plan has no limit.
    public var total: Int? { watch(); return state.total }
    /// How much has been used in the current window.
    public var used: Int { watch(); return state.used }
    /// Messages or tokens. Nil until loaded.
    public var unit: AllowanceStatus.Unit? { watch(); return state.unit }
    /// When the window ends and the count starts again. Nil for an allowance that never resets,
    /// and before the person's first counted message.
    public var resetsAt: Date? { watch(); return state.resetsAt }
    /// Whether nothing is left: chat refuses with `ReallmError.allowanceUsedUp` until `resetsAt`.
    public var isUsedUp: Bool { watch(); return (state.remaining ?? 1) <= 0 }
    /// Whether it counts signed-in users only and the person isn't signed in: chat refuses with
    /// `ReallmError.signInRequired` until the app sets `Reallm.userID`.
    public var signInRequired: Bool { watch(); return state.signInRequired }
    /// Whether the numbers have been read from the server for the current person and plan.
    public var isLoaded: Bool { watch(); return state.isLoaded }

    /// Reads the numbers from the server now, for every `Allowance`.
    /// - Throws: `ReallmError.notConfigured`, an entree token failure, `ReallmError.rejected`,
    ///   or `URLError`. The numbers already shown stay.
    public func refresh() async throws {
        try await registry.refresh()
    }

    struct State: Equatable {
        var unit: AllowanceStatus.Unit?
        var used = 0
        var total: Int?
        var remaining: Int?
        var resetsAt: Date?
        var signInRequired = false
        var isLoaded = false
    }

    private var state = State()
    private unowned let registry: AllowanceRegistry
    /// Whether a property has been read: only then does it load, and refresh later.
    @ObservationIgnored private(set) var isWatched = false

    init(slug: String, registry: AllowanceRegistry) {
        self.slug = slug
        self.registry = registry
        sync(registry.store.entry(slug))
    }

    /// Takes what the store knows. Called from the registry, never while a view reads.
    func sync(_ entry: AllowanceStore.Entry) {
        var next = State(isLoaded: entry.loaded || entry.status != nil)
        if let status = entry.status {
            next.unit = status.unit
            next.used = status.used
            next.total = status.total
            next.remaining = status.remaining
            next.resetsAt = status.resetsAt
            next.signInRequired = status.signInRequired
        }
        switch entry.refusal {
        case .usedUp(let resetsAt):
            next.remaining = 0
            next.resetsAt = resetsAt
        case .signInRequired:
            next.signInRequired = true
        case nil:
            break
        }
        if next != state { state = next }
    }

    /// A read: start loading if nothing has been, without touching observed state.
    private func watch() {
        if !isWatched {
            isWatched = true
            registry.scheduleReset()
        }
        registry.loadIfNeeded()
    }
}

/// The `Allowance` objects, one per slug, and the one read of `GET /v1/allowances` they share.
@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
@MainActor
final class AllowanceRegistry {
    static let shared = AllowanceRegistry(store: .shared) {
        _ = try await AllowanceStore.fetch(core: ReallmCore.current())
    }

    /// How long a failed or finished read waits before a property read tries again.
    static let retryDelay: TimeInterval = 30

    /// How long after `resetsAt` the re-read waits, so the window has surely ended on the server.
    static let resetMargin: TimeInterval = 1

    let store: AllowanceStore
    private let load: @Sendable () async throws -> Void
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var instances: [String: Allowance] = [:]
    /// The read in flight, and the person and plan it's for.
    private(set) var loading: Task<Void, any Error>?
    private var loadingGeneration = -1
    private var loadNumber = 0
    private var lastAttempt: Date?
    nonisolated(unsafe) private var observers: [any NSObjectProtocol] = []
    /// The re-read after a counted reply ends.
    nonisolated(unsafe) private var settling: Task<Void, Never>?
    /// The re-read at the soonest `resetsAt`, and that time.
    nonisolated(unsafe) private var resetting: Task<Void, Never>?
    private var resetTarget: Date?

    /// - Parameters:
    ///   - now, sleep: The clock the timed re-reads use. Tests pass their own.
    ///   - load: Reads `GET /v1/allowances` into `store`.
    init(
        store: AllowanceStore,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        load: @escaping @Sendable () async throws -> Void
    ) {
        self.store = store
        self.now = now
        self.sleep = sleep
        self.load = load
        store.addListener { [weak self] change in
            Task { @MainActor in self?.storeChanged(change) }
        }
        let center = NotificationCenter.default
        // The person or plan changed: the store forgets, and tells `storeChanged`. Firebase is
        // asked about its user on the main queue, never on whatever thread it posted from.
        for (name, queue) in [(Identity.didChange, nil), (FirebaseUser.authStateDidChange, OperationQueue.main)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: queue) { _ in
                store.noteIdentity(Identity.current())
            })
        }
        if let foreground = Self.foreground {
            observers.append(center.addObserver(forName: foreground, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.reloadIfWatched() }
            })
        }
    }

    /// When the app comes to the foreground.
    private static var foreground: Notification.Name? {
        #if canImport(UIKit) && !os(watchOS)
        UIApplication.willEnterForegroundNotification
        #elseif canImport(AppKit)
        NSApplication.willBecomeActiveNotification
        #else
        nil
        #endif
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        settling?.cancel()
        resetting?.cancel()
    }

    func allowance(_ slug: String) -> Allowance {
        if let known = instances[slug] { return known }
        let made = Allowance(slug: slug, registry: self)
        instances[slug] = made
        return made
    }

    /// From a property read: reads the server unless it's loaded, already reading, or tried
    /// in the last `retryDelay` seconds.
    func loadIfNeeded() {
        guard !store.isLoaded, !isLoading else { return }
        if let lastAttempt, now().timeIntervalSince(lastAttempt) < Self.retryDelay { return }
        start()
    }

    /// Reads the server now and waits for it.
    func refresh() async throws {
        try await start().value
    }

    private var isLoading: Bool {
        loading != nil && loadingGeneration == store.currentGeneration
    }

    /// Starts a read, or joins the one in flight for the same person and plan. `fresh` always
    /// starts one: the read in flight may have begun before the server's numbers changed.
    @discardableResult
    private func start(fresh: Bool = false) -> Task<Void, any Error> {
        if !fresh, isLoading, let loading { return loading }
        loadNumber += 1
        let number = loadNumber
        lastAttempt = now()
        loadingGeneration = store.currentGeneration
        let task = Task { [load] in
            defer {
                if self.loadNumber == number { self.loading = nil }
                self.syncAll()
            }
            try await load()
        }
        loading = task
        return task
    }

    private func storeChanged(_ change: AllowanceStore.Change) {
        syncAll()
        switch change {
        case .values: break
        case .identity:
            settling?.cancel()
            settling = nil
            reloadIfWatched()
        case .stale(let after): settle(after: after)
        }
    }

    private var isWatched: Bool {
        instances.values.contains(where: \.isWatched)
    }

    private func reloadIfWatched() {
        guard isWatched else { return }
        start()
    }

    /// Reads again once the server has settled a counted reply. A later reply's settling
    /// replaces an earlier one's, so a tool loop's rounds share a read when they come quickly.
    private func settle(after delay: TimeInterval) {
        guard isWatched else { return }
        settling?.cancel()
        guard delay > 0 else {
            settling = nil
            start(fresh: true)
            return
        }
        settling = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.settling = nil
            self.start(fresh: true)
        }
    }

    /// Keeps one re-read waiting for the soonest `resetsAt` among the allowances known, so a
    /// used-up allowance clears while the app stays open. Only while one is watched.
    func scheduleReset() {
        let target = isWatched ? store.soonestReset(after: now()) : nil
        guard target != resetTarget else { return }
        resetting?.cancel()
        resetting = nil
        resetTarget = target
        guard let target else { return }
        let delay = target.timeIntervalSince(now()) + Self.resetMargin
        resetting = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.resetting = nil
            self.resetTarget = nil
            self.start(fresh: true)
        }
    }

    private func syncAll() {
        for (slug, allowance) in instances { allowance.sync(store.entry(slug)) }
        scheduleReset()
    }
}
#endif
