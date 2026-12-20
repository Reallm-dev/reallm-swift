//
//  ReallmError.swift
//  Reallm
//

import Foundation

/// What the Reallm SDK throws on its own.
///
/// Network failures still arrive as `URLError`, and a structured reply that does not
/// match your type as `DecodingError`.
public enum ReallmError: Error, Equatable, Sendable {
    /// `Chat` was used before `Reallm.configure(appKey:baseURL:)`.
    case notConfigured
    /// App Attest is unavailable here (the Simulator, a Mac) and no developer token is set.
    /// To test here, set `REALLM_DEVELOPER_TOKEN` in the Xcode scheme.
    case appAttestUnavailable
    /// The Reallm API, or the provider behind chat, refused the request.
    ///
    /// `code` is the machine-readable reason when there is one, for example
    /// `invalid_developer_token`, `no_provider_configured`, or `counter_replay`.
    case rejected(status: Int, code: String?, message: String?)
    /// A reply failed partway, after it had started.
    ///
    /// A stream throws this after the text it already yielded. `code` is the provider's,
    /// such as `"429"` or `"server_error"`, or `stream_interrupted` when the stream broke
    /// or ended early, between the app and Reallm or between Reallm and the provider.
    case replyFailed(code: String?, message: String?)
    /// A reply the SDK could not read.
    case invalidResponse
    /// The model kept calling tools past `Chat.maxToolRounds`.
    case toolRoundsExceeded(limit: Int)
    /// A `Chat` without a model whose messages don't start with `.prompt(…)`.
    case modelRequired
    /// Apple's model can't run here right now. Check `Reallm.Apple.onDevice.availability`
    /// (or `.privateCloud`) first, or fall back with `Reallm.Apple.onDevice.or("alias-…")`.
    case appleModelUnavailable(AppleUnavailableReason)
    /// The chat asks Apple's model for something it can't do, such as a forced tool call,
    /// a `.prompt(…)` message, or a schema it can't follow. The message says what.
    case unsupportedByAppleModel(String)
    /// The request or its reply was blocked: by the project's safeguards or a provider's own
    /// content filter on Reallm, or by Apple's guardrails (or the model refusing) on Apple's models. It never says which
    /// check or why; tell the person you can't help with that.
    ///
    /// A stream can throw it after some text: that text was the start of a reply that
    /// won't be finished, so take it away. `LiveReply` does that for you. Nothing from the
    /// blocked turn joins the conversation, so the person can carry on with another message.
    case blocked
    /// A message, or a Prompt's input, is longer than the project allows. `input` names the
    /// Prompt's input, and is nil for a message. Nothing was sent to the model.
    case tooLong(maxCharacters: Int, input: String?)
    /// The account behind the app already has as many chat requests in progress as its plan
    /// allows (`limit`, its simultaneous requests), across all its apps. Nothing was sent to a
    /// model. Try again after `retryAfter` seconds, when another request may have finished.
    /// A `limit` of 0 means chat is turned off for the account: trying again won't help.
    /// Apple's models never count: they run on the device.
    case tooManySimultaneousRequests(limit: Int, retryAfter: TimeInterval)
    /// This person (or this device) has used all of an allowance, the project's limit on
    /// what each of its users may use. `allowance` is its slug, as `Reallm.allowance(_:)` takes it.
    /// Nothing was sent to a model, and nothing was counted. More is available at `resetsAt`;
    /// it's nil for an allowance that never resets.
    case allowanceUsedUp(allowance: String, resetsAt: Date?)
    /// The account behind the app has used its plan's requests for this month (`limit`), on
    /// a plan that pauses at its number. Nothing was sent to a model. Requests start again
    /// at `resetsAt`, midnight UTC on the first of next month, or as soon as the account
    /// moves to a bigger plan. Apple's models never count: they run on the device.
    case monthlyRequestsUsedUp(limit: Int, resetsAt: Date?)
    /// An allowance counts each signed-in user, and this request has no user id: ask the person
    /// to sign in, then set `Reallm.userID`. `allowance` is its slug. Nothing was sent to a model.
    case signInRequired(allowance: String)
}

/// Why one of Apple's models can't run (`ReallmApple`).
public enum AppleUnavailableReason: Sendable, Equatable, Hashable {
    /// The OS is too old (the on-device model needs 26.4, Private Cloud Compute 27),
    /// the platform has no Apple models (tvOS), or the app was built without them.
    case systemTooOld
    /// This device will never run it. Hide the feature.
    case deviceNotEligible
    /// The person has Apple Intelligence switched off. Asking once is fair.
    case appleIntelligenceOff
    /// Still downloading, or otherwise not ready yet. Try again later.
    case notReady
    /// Private Cloud Compute's daily limit for this person is used up.
    case limitReached(resetsAt: Date?)
    /// The app doesn't have the Private Cloud Compute entitlement.
    case notEntitled
    /// A reason Apple added after this SDK, with Apple's description.
    case other(String)

    /// The reason as run reports and the console name it.
    public var code: String {
        switch self {
        case .systemTooOld: "system_too_old"
        case .deviceNotEligible: "device_not_eligible"
        case .appleIntelligenceOff: "apple_intelligence_off"
        case .notReady: "not_ready"
        case .limitReached: "limit_reached"
        case .notEntitled: "not_entitled"
        case .other: "other"
        }
    }
}

/// A reply that failed after a tool had already run.
///
/// Tools can do things (send a message, save a record), so the messages so far come
/// with the error: add them to your list and continue from there, rather than run the
/// tools again.
public struct ChatInterrupted: Error, Sendable {
    /// What the reply added before it failed: assistant turns and tool results.
    public let messages: [Message]
    /// What went wrong: a `ReallmError`, a `URLError`, or a `DecodingError`.
    public let underlying: any Error
}

extension ChatInterrupted: LocalizedError {
    public var errorDescription: String? {
        (underlying as? LocalizedError)?.errorDescription ?? String(describing: underlying)
    }
}

extension ReallmError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Call Reallm.configure(appKey:baseURL:) before using Chat."
        case .appAttestUnavailable:
            "App Attest is unavailable on this device and no developer token is set. "
                + "In the Simulator, set REALLM_DEVELOPER_TOKEN in the Xcode scheme."
        case .rejected(let status, let code, let message):
            "The Reallm API refused the request (HTTP \(status)\(code.map { ", \($0)" } ?? ""))"
                + (message.map { ": \($0)" } ?? ".")
        case .replyFailed(let code, let message):
            "The reply stopped partway\(code.map { " (\($0))" } ?? "")"
                + (message.map { ": \($0)" } ?? ".")
        case .invalidResponse:
            "The Reallm API sent a reply the SDK could not read."
        case .toolRoundsExceeded(let limit):
            "The model was still calling tools after \(limit) rounds."
        case .modelRequired:
            "Chat needs a model, unless its messages start with .prompt(…)."
        case .appleModelUnavailable(let reason):
            "Apple's model can't run here: " + reason.sentence
        case .unsupportedByAppleModel(let what):
            "Apple's model can't do this: \(what)"
        case .blocked:
            "The request or its reply was blocked."
        case .tooLong(let maxCharacters, let input):
            (input.map { "The input \($0)" } ?? "The message") + " is longer than \(maxCharacters) characters."
        case .tooManySimultaneousRequests(0, _):
            "This app's account can't make chat requests at the moment."
        case .tooManySimultaneousRequests(let limit, let retryAfter):
            "This app's account allows \(limit) simultaneous request\(limit == 1 ? "" : "s"), and that many are "
                + "in progress. Try again in \(retryAfter.formatted()) second\(retryAfter == 1 ? "" : "s")."
        case .monthlyRequestsUsedUp(let limit, let resetsAt):
            "This app's account has used its \(limit.formatted()) requests for this month"
                + (resetsAt.map { "; they start again \(ISO8601.string(from: $0))." } ?? ".")
        case .allowanceUsedUp(let allowance, let resetsAt):
            "The allowance \(allowance) is used up"
                + (resetsAt.map { "; more is available from \(ISO8601.string(from: $0))." } ?? ".")
        case .signInRequired(let allowance):
            "Sign in to use \(allowance)."
        }
    }
}

extension AppleUnavailableReason {
    fileprivate var sentence: String {
        switch self {
        case .systemTooOld: "this OS version doesn't have it."
        case .deviceNotEligible: "this device doesn't support Apple Intelligence."
        case .appleIntelligenceOff: "Apple Intelligence is turned off in Settings."
        case .notReady: "the model isn't ready yet. Try again later."
        case .limitReached(let resetsAt):
            "today's limit is used up" + (resetsAt.map { "; it resets \(ISO8601.string(from: $0))." } ?? ".")
        case .notEntitled: "the app doesn't have the Private Cloud Compute entitlement."
        case .other(let description): description
        }
    }
}

extension ReallmError {
    /// The server's error code, for deciding what to do with a stored App Attest key.
    var serverCode: String? {
        guard case .rejected(_, let code, _) = self else { return nil }
        return code
    }

    /// A rejection built from an error body. Understands Reallm's `{"error", "detail"}`,
    /// OpenAI-style `{"error": {"code", "message"}}` from the provider, and DRF's `{"detail"}`.
    static func rejected(status: Int, body: Data) -> ReallmError {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .rejected(status: status, code: nil, message: nil)
        }
        if let special = special(in: object) { return special }
        let found = reason(in: object)
        return .rejected(status: status, code: found.code, message: found.message)
    }

    /// The failure inside a reply that was accepted: a stream event or a whole reply with a
    /// top-level `error`, or a first choice with one. OpenRouter reports a provider failure
    /// after the response has started this way, with HTTP 200.
    static func replyFailure(in reply: [String: Any]) -> ReallmError? {
        let choice = (reply["choices"] as? [[String: Any]])?.first
        for holder in [reply, choice].compactMap({ $0 }) {
            guard let error = holder["error"], !(error is NSNull) else { continue }
            if let special = special(in: holder) { return special }
            let found = reason(in: holder)
            return .replyFailed(code: found.code, message: found.message)
        }
        return nil
    }

    /// Reallm's own codes that have a case of their own: a safeguard's block, as an HTTP
    /// error or a stream's last event, a character limit, the account's simultaneous requests,
    /// and a used-up allowance or one that needs a signed-in user.
    private static func special(in object: [String: Any]) -> ReallmError? {
        switch reason(in: object).code {
        case "safeguard_blocked":
            return .blocked
        case "too_long":
            guard let limit = (object["max_chars"] as? NSNumber)?.intValue else { return nil }
            return .tooLong(maxCharacters: limit, input: object["input"] as? String)
        case "too_many_simultaneous_requests":
            guard let limit = (object["limit"] as? NSNumber)?.intValue else { return nil }
            let retryAfter = (object["retry_after"] as? NSNumber)?.doubleValue ?? 1
            return .tooManySimultaneousRequests(limit: limit, retryAfter: retryAfter)
        case "monthly_requests_used_up":
            guard let limit = (object["limit"] as? NSNumber)?.intValue else { return nil }
            let resetsAt = (object["resets_at"] as? String).flatMap(ISO8601.date(from:))
            return .monthlyRequestsUsedUp(limit: limit, resetsAt: resetsAt)
        case "allowance_used_up":
            guard let allowance = object["allowance"] as? String else { return nil }
            let resetsAt = (object["resets_at"] as? String).flatMap(ISO8601.date(from:))
            return .allowanceUsedUp(allowance: allowance, resetsAt: resetsAt)
        case "sign_in_required":
            guard let allowance = object["allowance"] as? String else { return nil }
            return .signInRequired(allowance: allowance)
        default:
            return nil
        }
    }

    private static func reason(in object: [String: Any]) -> (code: String?, message: String?) {
        if let code = object["error"] as? String {
            return (code, object["detail"] as? String)
        }
        if let nested = object["error"] as? [String: Any] {
            let code = (nested["code"] as? String)
                ?? (nested["code"] as? NSNumber)?.stringValue
                ?? (nested["type"] as? String)
            return (code, nested["message"] as? String)
        }
        return (nil, object["detail"] as? String)
    }
}
