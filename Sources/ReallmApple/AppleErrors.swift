//
//  AppleErrors.swift
//  ReallmApple
//

import Foundation
@_spi(ReallmApple) import Reallm
#if canImport(FoundationModels) && !os(tvOS)
import FoundationModels
#endif

/// Apple's errors as `ReallmError`, so an app catches the same errors for every model.
enum AppleErrors {
    /// Leaves anything that isn't one of Apple's Foundation Models errors as it is.
    static func map(_ error: Error) -> Error {
        if error is ReallmError || error is CancellationError || error is ChatInterrupted { return error }
        #if canImport(FoundationModels) && !os(tvOS)
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *),
           let cloud = error as? PrivateCloudComputeLanguageModel.Error,
           case .quotaLimitReached(let reached) = cloud {
            return ReallmError.appleModelUnavailable(.limitReached(resetsAt: reached.resetDate))
        }
        #endif
        if String(reflecting: type(of: error)).hasPrefix("FoundationModels.") {
            return map(caseName: caseName(of: error), description: (error as? LocalizedError)?.errorDescription
                ?? String(describing: error))
        }
        // Some of Apple's errors arrive as plain NSErrors in its domains, with the cause underneath.
        let ns = error as NSError
        guard ns.domain.hasPrefix("FoundationModels.") || ns.domain.hasPrefix("ModelManager") else { return error }
        return ReallmError.replyFailed(code: "apple_error", message: chain(of: ns))
    }

    /// "FoundationModels.LanguageModelError -1 ← ModelManagerServices.ModelManagerError 1046".
    static func chain(of error: NSError) -> String {
        var links = ["\(error.domain) \(error.code)"]
        var current = error
        while let next = (current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError])?.first
            ?? current.userInfo[NSUnderlyingErrorKey] as? NSError {
            links.append("\(next.domain) \(next.code)")
            current = next
        }
        return links.joined(separator: " ← ")
    }

    /// By the case's name, which reads the same for `GenerationError` (before OS 27),
    /// `LanguageModelError` and Private Cloud Compute's errors.
    static func map(caseName: String?, description: String) -> ReallmError {
        switch caseName {
        case "exceededContextWindowSize", "contextSizeExceeded":
            .replyFailed(code: "context_size_exceeded", message: description)
        case "assetsUnavailable":
            .appleModelUnavailable(.notReady)
        case "guardrailViolation", "refusal":
            .blocked
        case "unsupportedLanguageOrLocale":
            .replyFailed(code: "unsupported_language", message: description)
        case "rateLimited":
            .replyFailed(code: "rate_limited", message: description)
        case "timeout":
            .replyFailed(code: "timeout", message: description)
        case "decodingFailure":
            .replyFailed(code: "decoding_failure", message: description)
        case "concurrentRequests":
            .replyFailed(code: "concurrent_requests", message: description)
        case "networkFailure":
            .replyFailed(code: "network_failure", message: description)
        case "serviceUnavailable":
            .replyFailed(code: "service_unavailable", message: description)
        case "quotaLimitReached":
            .appleModelUnavailable(.limitReached(resetsAt: nil))
        case "unsupportedGuide", "unsupportedGenerationGuide", "unsupportedCapability", "unsupportedTranscriptContent":
            .unsupportedByAppleModel(description)
        default:
            .replyFailed(code: "apple_error", message: description)
        }
    }

    /// For a run report: `refusal` when the model refused, else `guardrail_violation`.
    static func blockedCode(of error: Error) -> String {
        caseName(of: error) == "refusal" ? "refusal" : "guardrail_violation"
    }

    static func caseName(of error: Error) -> String? {
        if let label = Mirror(reflecting: error).children.first?.label { return label }
        // A case without a payload reflects as its name.
        let text = String(describing: error)
        return text.allSatisfy { $0.isLetter || $0.isNumber } ? text : nil
    }
}
