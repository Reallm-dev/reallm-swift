//
//  AppleModels.swift
//  ReallmApple
//

import Foundation
@_spi(ReallmApple) import Reallm
#if canImport(FoundationModels) && !os(tvOS)
import FoundationModels
#endif

// MARK: Model ids

extension String {
    /// Apple's on-device model (iOS, macOS and visionOS 26.4 and later): free, private, works offline.
    /// Check `Reallm.Apple.onDevice.isAvailable` first, or use `Reallm.Apple.onDevice.or("alias-…")`.
    public static let appleOnDevice: String = {
        AppleEngine.registerOnce
        return AppleModel.Kind.onDevice.id
    }()

    /// Apple's model on Private Cloud Compute (OS 27 and later): 32K context and reasoning.
    /// Needs Apple's Private Cloud Compute entitlement, and a daily limit applies per person.
    public static let applePrivateCloud: String = {
        AppleEngine.registerOnce
        return AppleModel.Kind.privateCloud.id
    }()

    /// The on-device model with other guardrails. `.permissiveContentTransformations` suits
    /// rewriting or summarizing text the person supplied.
    public static func appleOnDevice(guardrails: AppleGuardrails) -> String {
        AppleEngine.registerOnce
        switch guardrails {
        case .default: return AppleModel.Kind.onDevice.id
        case .permissiveContentTransformations: return AppleModel.Kind.onDevice.id + "?guardrails=permissive"
        }
    }
}

/// How strictly Apple's safety filters treat the on-device model's input and output.
public enum AppleGuardrails: Sendable {
    case `default`
    /// Looser, for transforming text the person gave the app.
    case permissiveContentTransformations
}

// MARK: Reallm.Apple

extension Reallm {
    /// Apple's models, run on the device through the same `Chat` as every other model.
    public enum Apple {
        /// Apple's on-device model.
        public static let onDevice: AppleModel = {
            AppleEngine.registerOnce
            return AppleModel(kind: .onDevice)
        }()

        /// Apple's model on Private Cloud Compute.
        public static let privateCloud: AppleModel = {
            AppleEngine.registerOnce
            return AppleModel(kind: .privateCloud)
        }()

        /// Whether requests answered by Apple's models are reported to the Reallm console's
        /// Logs and Usage (free, metadata only, never the messages). On by default once
        /// `Reallm.configure` has been called; `false` also drops reports not sent yet.
        public static var reportsRuns: Bool {
            get { RunReporter.shared.isEnabled }
            set { RunReporter.shared.isEnabled = newValue }
        }
    }
}

/// One of Apple's models: whether it can run here and now, and why not.
public struct AppleModel: Sendable {
    enum Kind: Sendable {
        case onDevice, privateCloud

        var id: String {
            switch self {
            case .onDevice: LocalModels.applePrefix + "on-device"
            case .privateCloud: LocalModels.applePrefix + "private-cloud"
            }
        }
    }

    let kind: Kind

    /// The id to use as a `Chat`'s model: `.appleOnDevice` or `.applePrivateCloud`.
    public var id: String { kind.id }

    public enum Availability: Sendable, Equatable {
        case available
        case unavailable(AppleUnavailableReason)
    }

    /// Asks Apple afresh on every read.
    public var availability: Availability {
        AppleAvailability.current(kind)
    }

    public var isAvailable: Bool { availability == .available }

    /// This model's id when it can run right now, `fallback` otherwise:
    /// `Chat(messages: messages, model: Reallm.Apple.onDevice.or("alias-smart"))`.
    public func or(_ fallback: String) -> String {
        isAvailable ? id : fallback
    }

    /// The most tokens a request can hold (instructions, history, tools and reply),
    /// nil when Apple doesn't say.
    public func contextSize() async -> Int? {
        await AppleAvailability.contextSize(kind)
    }

    /// Private Cloud Compute's daily limit for this person; nil for the on-device model
    /// and where Private Cloud Compute isn't available.
    public var quota: Quota? {
        AppleAvailability.quota(kind)
    }

    public struct Quota: Sendable, Equatable {
        public let isLimitReached: Bool
        public let isApproachingLimit: Bool
        /// When the limit resets, if Apple says.
        public let resetsAt: Date?
        /// Whether Apple suggests a way to raise the limit (an iCloud+ plan).
        public let canRaiseLimit: Bool
    }
}

// MARK: Asking Apple

enum AppleAvailability {
    static func current(_ kind: AppleModel.Kind) -> AppleModel.Availability {
        #if canImport(FoundationModels) && !os(tvOS)
        switch kind {
        case .onDevice:
            #if os(watchOS)
            return .unavailable(.systemTooOld)
            #else
            guard #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) else { return .unavailable(.systemTooOld) }
            return onDevice(SystemLanguageModel.default.availability)
            #endif
        case .privateCloud:
            guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
                return .unavailable(.systemTooOld)
            }
            // Without the entitlement, Apple's framework stops the app on the first request
            // (a fatal error, not a thrown one), so the request must never be made.
            guard AppleEntitlements.privateCloudCompute else { return .unavailable(.notEntitled) }
            let model = PrivateCloudComputeLanguageModel()
            let quota = model.quotaUsage
            return privateCloud(model.availability, limitReached: quota.isLimitReached, resetsAt: quota.resetDate)
        }
        #else
        return .unavailable(.systemTooOld)
        #endif
    }

    static func contextSize(_ kind: AppleModel.Kind) async -> Int? {
        #if canImport(FoundationModels) && !os(tvOS)
        switch kind {
        case .onDevice:
            #if os(watchOS)
            return nil
            #else
            guard #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) else { return nil }
            return SystemLanguageModel.default.contextSize
            #endif
        case .privateCloud:
            guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else { return nil }
            return try? await PrivateCloudComputeLanguageModel().contextSize
        }
        #else
        return nil
        #endif
    }

    static func quota(_ kind: AppleModel.Kind) -> AppleModel.Quota? {
        #if canImport(FoundationModels) && !os(tvOS)
        guard kind == .privateCloud, #available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *) else {
            return nil
        }
        let usage = PrivateCloudComputeLanguageModel().quotaUsage
        let approaching: Bool
        switch usage.status {
        case .belowLimit(let below): approaching = below.isApproachingLimit
        case .limitReached: approaching = true
        @unknown default: approaching = false
        }
        return AppleModel.Quota(
            isLimitReached: usage.isLimitReached, isApproachingLimit: approaching,
            resetsAt: usage.resetDate, canRaiseLimit: usage.limitIncreaseSuggestion != nil
        )
        #else
        return nil
        #endif
    }

    #if canImport(FoundationModels) && !os(tvOS) && !os(watchOS)
    @available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
    static func onDevice(_ availability: SystemLanguageModel.Availability) -> AppleModel.Availability {
        switch availability {
        case .available: return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .unavailable(.deviceNotEligible)
            case .appleIntelligenceNotEnabled: return .unavailable(.appleIntelligenceOff)
            case .modelNotReady: return .unavailable(.notReady)
            @unknown default: return .unavailable(.other(String(describing: reason)))
            }
        @unknown default: return .unavailable(.other(String(describing: availability)))
        }
    }
    #endif

    #if canImport(FoundationModels) && !os(tvOS)
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    static func privateCloud(
        _ availability: PrivateCloudComputeLanguageModel.Availability, limitReached: Bool, resetsAt: Date?
    ) -> AppleModel.Availability {
        switch availability {
        case .available:
            return limitReached ? .unavailable(.limitReached(resetsAt: resetsAt)) : .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .unavailable(.deviceNotEligible)
            case .systemNotReady: return .unavailable(.notReady)
            @unknown default: return .unavailable(.other(String(describing: reason)))
            }
        }
    }
    #endif
}

/// Whether this app was signed with an entitlement. iOS has no public call for an app's
/// own entitlements, but they're in its executable: an XML plist in the code signature,
/// or in the `__entitlements` section of a Simulator build. Read once, memory-mapped.
enum AppleEntitlements {
    /// `com.apple.developer.private-cloud-compute`, spelled backwards here so the SDK's own
    /// copy of the string can't be mistaken for the app's entitlement.
    static let privateCloudCompute: Bool = granted(String("etupmoc-duolc-etavirp.repoleved.elppa.moc".reversed()))

    static func granted(_ entitlement: String, in executable: URL? = Bundle.main.executableURL) -> Bool {
        guard let executable, let binary = try? Data(contentsOf: executable, options: .alwaysMapped) else { return false }
        return granted(entitlement, inSignature: binary)
    }

    /// The key's value is `<true/>`, or an array (Private Cloud Compute's is a list of uses).
    static func granted(_ entitlement: String, inSignature binary: Data) -> Bool {
        let key = Data("<key>\(entitlement)</key>".utf8)
        var searchFrom = binary.startIndex
        while let found = binary.range(of: key, in: searchFrom..<binary.endIndex) {
            let after = binary[found.upperBound..<min(found.upperBound + 64, binary.endIndex)]
            let text = String(decoding: after, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("<true/>") || (text.hasPrefix("<array>") && !text.hasPrefix("<array/>")) { return true }
            searchFrom = found.upperBound
        }
        return false
    }
}
