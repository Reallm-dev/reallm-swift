//
//  AllowanceStore.swift
//  Reallm
//

import Foundation

/// Where one allowance stands for the person using the app: how much they've used of it,
/// how much is left, and when it resets.
///
/// An allowance is the project's limit on what each user or device may use, made in the
/// console's Allowances tab. The server counts; the app only reads.
public struct AllowanceStatus: Sendable, Hashable {
    /// What an allowance counts.
    public enum Unit: String, Sendable, Hashable {
        /// Each message the person sends, with its reply. Tool rounds don't count again.
        case messages
        /// The input and output tokens the providers reported, added once a reply ends.
        /// The message that crosses the line may go over.
        case tokens
    }

    /// The allowance's slug, as the console shows it, such as `daily-messages`.
    public var allowance: String
    /// Messages or tokens.
    public var unit: Unit
    /// How much has been used in the current window. 0 for a plan with no limit.
    public var used: Int
    /// How much the window allows: the person's plan's amount, else the allowance's own.
    /// Nil when their plan has no limit.
    public var total: Int?
    /// How much is left in the window, never below 0. Nil when their plan has no limit.
    public var remaining: Int?
    /// When the window ends and the count starts again. Nil for an allowance that never resets,
    /// and before the person's first counted message.
    public var resetsAt: Date?
    /// The slugs of the Prompts the allowance covers. Nil when it covers every request.
    public var prompts: [String]?
    /// Whether this allowance counts signed-in users only and the person isn't signed in:
    /// chat refuses them with `ReallmError.signInRequired` until the app sets `Reallm.userID`.
    public var signInRequired: Bool

    /// A status of your own, for previews and tests.
    public init(allowance: String, unit: Unit, used: Int, total: Int?, remaining: Int?,
                resetsAt: Date?, prompts: [String]? = nil, signInRequired: Bool = false) {
        self.allowance = allowance
        self.unit = unit
        self.used = used
        self.total = total
        self.remaining = remaining
        self.resetsAt = resetsAt
        self.prompts = prompts
        self.signInRequired = signInRequired
    }
}

extension AllowanceStatus {
    /// One entry of `GET /v1/allowances` or of a chat response's `Reallm-Allowances` header.
    /// Nil for an entry the SDK can't read, such as a unit added after it.
    init?(_ value: JSONValue) {
        guard let allowance = value["allowance"]?.string,
              let unit = value["unit"]?.string.flatMap(Unit.init(rawValue:)) else { return nil }
        self.init(
            allowance: allowance,
            unit: unit,
            used: value["used"]?.int ?? 0,
            total: value["total"]?.int,
            remaining: value["remaining"]?.int,
            resetsAt: value["resets_at"]?.string.flatMap(ISO8601.date(from:)),
            prompts: value["prompts"]?.array?.compactMap(\.string),
            signInRequired: value["sign_in_required"] == .bool(true)
        )
    }

    /// A chat response's `Reallm-Allowances`: a JSON array of entries. Nil when it doesn't read.
    static func header(_ raw: String) -> [AllowanceStatus]? {
        guard let entries = (try? JSONValue(parsing: Data(raw.utf8)))?.array else { return nil }
        return entries.compactMap(AllowanceStatus.init)
    }
}

extension Reallm {
    /// Every allowance that's on for the person using the app, by slug: a snapshot, read from
    /// the server. It counts nothing.
    ///
    /// ```swift
    /// let daily = try await Reallm.allowances()["daily-messages"]
    /// ```
    ///
    /// An allowance missing from the result is off, or doesn't exist. On iOS 17 and later,
    /// `Reallm.allowance(_:)` keeps one up to date for a SwiftUI view.
    /// - Throws: `ReallmError.notConfigured`, an entree token failure, `ReallmError.rejected`,
    ///   or `URLError`.
    public static func allowances() async throws -> [String: AllowanceStatus] {
        try await AllowanceStore.fetch(core: ReallmCore.current())
    }
}

/// What the SDK knows of the project's allowances for the person using the app: filled from
/// `GET /v1/allowances`, from the `Reallm-Allowances` header on every chat response, and from
/// chat's allowance errors. `Allowance` objects read from it.
///
/// Everything it holds belongs to one person and plan. When either changes, it forgets what it
/// knew, and anything already in flight for the earlier one is dropped when it lands.
final class AllowanceStore: @unchecked Sendable {
    static let shared = AllowanceStore()

    /// Why listeners are told.
    enum Change: Sendable, Equatable {
        /// The numbers changed.
        case values
        /// The person or plan changed: the numbers are gone until the next read.
        case identity
        /// A reply the header counted has ended, and the server changes the numbers as it ends:
        /// it adds a reply's tokens, and gives back a message no provider answered. Read again
        /// `after` seconds from now (a stream's end reaches the app just before the server's).
        case stale(after: TimeInterval)
    }

    /// When a request started: which person and plan it was for, and how far the header
    /// updates had got, so a snapshot doesn't undo a newer header.
    struct Ticket: Sendable, Equatable {
        var generation: Int
        var sequence: Int
    }

    /// A refusal for an allowance the store has no numbers for yet.
    enum Refusal: Sendable, Equatable {
        case usedUp(resetsAt: Date?)
        case signInRequired
    }

    /// What an `Allowance` shows.
    struct Entry: Sendable, Equatable {
        var status: AllowanceStatus?
        var refusal: Refusal?
        /// Whether a full list has been read for this person and plan.
        var loaded: Bool
    }

    private let lock = NSLock()
    private var who: Identity.Who?
    private var generation = 0
    private var sequence = 0
    private var statuses: [String: AllowanceStatus] = [:]
    private var refusals: [String: Refusal] = [:]
    private var touched: [String: Int] = [:]
    private var loaded = false
    private var listeners: [@Sendable (Change) -> Void] = []

    /// Called on any thread, after the store has changed. A listener reads what it needs.
    func addListener(_ listener: @escaping @Sendable (Change) -> Void) {
        locked { listeners.append(listener) }
    }

    var currentGeneration: Int { locked { generation } }

    /// Whether a full list has been read for the current person and plan.
    var isLoaded: Bool { locked { loaded } }

    /// Notes who a request is for. A different person or plan than before empties the store.
    @discardableResult
    func noteIdentity(_ who: Identity.Who) -> Ticket {
        let (ticket, changed) = locked { () -> (Ticket, Bool) in
            defer { self.who = who }
            guard let known = self.who, known != who else {
                return (Ticket(generation: generation, sequence: sequence), false)
            }
            generation += 1
            statuses = [:]
            refusals = [:]
            touched = [:]
            loaded = false
            return (Ticket(generation: generation, sequence: sequence), true)
        }
        if changed { notify(.identity) }
        return ticket
    }

    func entry(_ slug: String) -> Entry {
        locked { Entry(status: statuses[slug], refusal: refusals[slug], loaded: loaded) }
    }

    /// A full list from `GET /v1/allowances`. Allowances a header updated since the read began keep
    /// the header's numbers.
    func applySnapshot(_ list: [AllowanceStatus], ticket: Ticket) {
        let applied = locked { () -> Bool in
            guard ticket.generation == generation else { return false }
            var next: [String: AllowanceStatus] = [:]
            for status in list { next[status.allowance] = status }
            var kept: [String: Refusal] = [:]
            for (slug, seen) in touched where seen > ticket.sequence {
                if let current = statuses[slug] {
                    next[slug] = current
                } else if let refusal = refusals[slug] {
                    if next[slug] != nil { next[slug]?.fold(refusal) } else { kept[slug] = refusal }
                }
            }
            refusals = kept
            statuses = next
            loaded = true
            return true
        }
        if applied { notify(.values) }
    }

    /// The entries of a chat response's `Reallm-Allowances`. The header has no Prompts or
    /// sign-in flag, so the Prompts already known are kept.
    func applyHeader(_ list: [AllowanceStatus], ticket: Ticket) {
        let applied = locked { () -> Bool in
            guard ticket.generation == generation else { return false }
            sequence += 1
            for var status in list {
                status.prompts = statuses[status.allowance]?.prompts
                status.signInRequired = false
                statuses[status.allowance] = status
                refusals[status.allowance] = nil
                touched[status.allowance] = sequence
            }
            return true
        }
        if applied { notify(.values) }
    }

    /// Chat refused the request for an allowance: it reads used up, or as needing sign-in.
    func applyRefusal(_ error: ReallmError, ticket: Ticket) {
        let applied = locked { () -> Bool in
            guard ticket.generation == generation else { return false }
            let slug: String
            let refusal: Refusal
            switch error {
            case .allowanceUsedUp(let allowance, let resetsAt):
                (slug, refusal) = (allowance, .usedUp(resetsAt: resetsAt))
            case .signInRequired(let allowance):
                (slug, refusal) = (allowance, .signInRequired)
            default:
                return false
            }
            if statuses[slug] != nil {
                statuses[slug]?.fold(refusal)
            } else {
                refusals[slug] = refusal
            }
            sequence += 1
            touched[slug] = sequence
            return true
        }
        if applied { notify(.values) }
    }

    /// How long after a stream ends the server has surely settled it.
    static let streamSettleDelay: TimeInterval = 1

    /// A counted reply has ended: read again if the server will have changed the numbers, which
    /// it does for tokens, and for a message it gives back after a failure.
    func replyEnded(_ counted: Counted, failed: Bool, streamed: Bool, ticket: Ticket) {
        guard counted.any, counted.tokens || failed else { return }
        guard locked({ ticket.generation == generation }) else { return }
        notify(.stale(after: streamed ? Self.streamSettleDelay : 0))
    }

    /// The soonest `resetsAt` after `now` among the allowances known, when the numbers change.
    func soonestReset(after now: Date) -> Date? {
        locked {
            var dates = statuses.values.compactMap(\.resetsAt)
            for case .usedUp(let resetsAt?) in refusals.values { dates.append(resetsAt) }
            return dates.filter { $0 > now }.min()
        }
    }

    private func notify(_ change: Change) {
        for listener in locked({ listeners }) { listener(change) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

extension AllowanceStatus {
    /// What a refusal says about numbers already known.
    fileprivate mutating func fold(_ refusal: AllowanceStore.Refusal) {
        switch refusal {
        case .usedUp(let resetsAt):
            remaining = 0
            if let total { used = max(used, total) }
            self.resetsAt = resetsAt
        case .signInRequired:
            signInRequired = true
        }
    }
}

// MARK: The server

extension AllowanceStore {
    static let header = "Reallm-Allowances"

    /// `GET /v1/allowances` for the person using the app, which also fills `core`'s store.
    static func fetch(core: ReallmCore) async throws -> [String: AllowanceStatus] {
        let who = Identity.current()
        let ticket = core.allowances.noteIdentity(who)
        let token = try await core.attestation.entreeToken()
        var request = URLRequest(url: InferenceRoute(baseURL: core.baseURL).url(path: "allowances"))
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue(token, forHTTPHeaderField: InferenceRoute.entreeTokenHeader)
        Identity.apply(who, to: &request)
        let (data, response) = try await core.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ReallmError.rejected(status: status, body: data.prefix(ChatTransport.bodyLimit))
        }
        guard let entries = (try? JSONValue(parsing: data))?["allowances"]?.array else {
            throw ReallmError.invalidResponse
        }
        let list = entries.compactMap(AllowanceStatus.init)
        core.allowances.applySnapshot(list, ticket: ticket)
        return Dictionary(list.map { ($0.allowance, $0) }, uniquingKeysWith: { _, last in last })
    }

    /// What a chat response's header counted.
    struct Counted: Sendable, Equatable {
        /// Whether the response carried numbers.
        var any = false
        /// Whether one of them counts tokens, which the server adds only once the reply ends.
        var tokens = false
    }

    /// The header's numbers on a chat response.
    @discardableResult
    func absorb(_ response: URLResponse, ticket: Ticket) -> Counted {
        guard let raw = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: Self.header),
              let list = AllowanceStatus.header(raw), !list.isEmpty else { return Counted() }
        applyHeader(list, ticket: ticket)
        return Counted(any: true, tokens: list.contains { $0.unit == .tokens })
    }

    /// A chat that failed with an allowance's refusal updates the numbers.
    func absorb(_ error: any Error, ticket: Ticket) {
        guard let error = error as? ReallmError else { return }
        switch error {
        case .allowanceUsedUp, .signInRequired: applyRefusal(error, ticket: ticket)
        default: break
        }
    }
}
