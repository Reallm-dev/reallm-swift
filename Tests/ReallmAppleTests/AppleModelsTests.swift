import Foundation
import Testing
@_spi(ReallmApple) @testable import Reallm
@testable import ReallmApple
#if canImport(FoundationModels)
import FoundationModels
#endif

struct AppleModelsTests {
    @Test func idsAreTheLocalOnes() {
        #expect(String.appleOnDevice == "@apple/on-device")
        #expect(String.applePrivateCloud == "@apple/private-cloud")
        #expect(String.appleOnDevice(guardrails: .default) == "@apple/on-device")
        #expect(String.appleOnDevice(guardrails: .permissiveContentTransformations) == "@apple/on-device?guardrails=permissive")
        #expect(Reallm.Apple.onDevice.id == .appleOnDevice)
        #expect(Reallm.Apple.privateCloud.id == .applePrivateCloud)
    }

    @Test func touchingAnIdRegistersTheEngine() throws {
        _ = String.appleOnDevice
        #expect(try LocalModels.engine(for: .appleOnDevice) is AppleEngine)
        #expect(try LocalModels.engine(for: .applePrivateCloud) is AppleEngine)
    }

    @Test func orPicksTheModelOnlyWhenItCanRun() {
        for model in [Reallm.Apple.onDevice, Reallm.Apple.privateCloud] {
            #expect(model.or("alias-smart") == (model.isAvailable ? model.id : "alias-smart"))
            #expect(model.isAvailable == (model.availability == .available))
        }
    }

    @Test func theOnDeviceModelHasNoQuota() {
        #expect(Reallm.Apple.onDevice.quota == nil)
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    @Test func onDeviceReasonsMapOneToOne() {
        #expect(AppleAvailability.onDevice(.available) == .available)
        #expect(AppleAvailability.onDevice(.unavailable(.deviceNotEligible)) == .unavailable(.deviceNotEligible))
        #expect(AppleAvailability.onDevice(.unavailable(.appleIntelligenceNotEnabled)) == .unavailable(.appleIntelligenceOff))
        #expect(AppleAvailability.onDevice(.unavailable(.modelNotReady)) == .unavailable(.notReady))
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @Test func privateCloudReasonsAndTheDailyLimit() {
        let resets = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(AppleAvailability.privateCloud(.available, limitReached: false, resetsAt: nil) == .available)
        #expect(AppleAvailability.privateCloud(.available, limitReached: true, resetsAt: resets)
            == .unavailable(.limitReached(resetsAt: resets)))
        #expect(AppleAvailability.privateCloud(.unavailable(.deviceNotEligible), limitReached: false, resetsAt: nil)
            == .unavailable(.deviceNotEligible))
        #expect(AppleAvailability.privateCloud(.unavailable(.systemNotReady), limitReached: false, resetsAt: nil)
            == .unavailable(.notReady))
    }
    #endif

    @Test func reasonsHaveTheirWireCodes() {
        let codes = [
            AppleUnavailableReason.systemTooOld, .deviceNotEligible, .appleIntelligenceOff, .notReady,
            .limitReached(resetsAt: nil), .notEntitled, .other("x"),
        ].map(\.code)
        #expect(codes == [
            "system_too_old", "device_not_eligible", "apple_intelligence_off", "not_ready", "limit_reached",
            "not_entitled", "other",
        ])
    }

    @Test func theEntitlementIsReadFromTheSignature() {
        let entitlement = "com.apple.developer.private-cloud-compute"
        func signature(_ plist: String) -> Data { Data(("\u{0}\u{1}garbage" + plist + "more").utf8) }
        #expect(AppleEntitlements.granted(entitlement, inSignature: signature(
            "<dict>\n\t<key>\(entitlement)</key>\n\t<true/>\n</dict>"
        )))
        #expect(AppleEntitlements.granted(entitlement, inSignature: signature(
            "<key>\(entitlement)</key><array><string>inference</string></array>"
        )))
        #expect(!AppleEntitlements.granted(entitlement, inSignature: signature("<key>\(entitlement)</key><false/>")))
        #expect(!AppleEntitlements.granted(entitlement, inSignature: signature("<key>\(entitlement)</key><array/>")))
        #expect(!AppleEntitlements.granted(entitlement, inSignature: signature("<key>com.apple.security.app-sandbox</key><true/>")))
        // The test runner isn't signed with it, so Private Cloud Compute says so.
        #expect(Reallm.Apple.privateCloud.availability == .unavailable(.notEntitled))
    }
}
