import Foundation
import Testing
@testable import Reallm

@Test func challengeURLKeepsSchemeHostPortAndSlashes() {
    let base = URL(string: "http://127.0.0.1:8000")!
    let url = AttestAPI.url(base: base, path: "v1/attest/challenge")
    #expect(url.absoluteString == "http://127.0.0.1:8000/v1/attest/challenge")
}

@Test func challengeURLPreservesBasePathPrefix() {
    let base = URL(string: "https://example.com/proxy")!
    let url = AttestAPI.url(base: base, path: "v1/keychain/entree")
    #expect(url.absoluteString == "https://example.com/proxy/v1/keychain/entree")
}

@Test func clientDataHashCoversRawChallengeBytes() throws {
    // SHA256(0x00 0xff), not SHA256("00ff").
    let hash = try AttestAPI.clientDataHash(challengeHex: "00ff")
    #expect(hash.map { String(format: "%02x", $0) }.joined() == "06eb7d6a69ee19e5fbdf749018d3d2abfa04bcbd1365db312eb86dc7169389b8")
}

@Test func clientDataHashRejectsOddLengthHex() {
    #expect(throws: ReallmError.invalidResponse) {
        try AttestAPI.clientDataHash(challengeHex: "abc")
    }
}

@Test func challengeRequestSendsAppKeyAndBypassesCache() {
    let request = AttestAPI.challengeRequest(
        appKey: "proj-key",
        baseURL: URL(string: "https://api.reallm.dev")!
    )
    #expect(request.httpMethod == "GET")
    #expect(request.url?.absoluteString == "https://api.reallm.dev/v1/attest/challenge")
    #expect(request.value(forHTTPHeaderField: "Reallm-App-Key") == "proj-key")
    #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
}

@Test func entreeRequestSendsAppKeyOnAttestationAndAssertion() throws {
    let base = URL(string: "http://127.0.0.1:8000")!
    let attest = try AttestAPI.entreeRequest(
        appKey: "proj-key",
        baseURL: base,
        body: ["key_id": "abc", "attestation": "def", "challenge": "aabb"]
    )
    #expect(attest.httpMethod == "POST")
    #expect(attest.url?.absoluteString == "http://127.0.0.1:8000/v1/keychain/entree")
    #expect(attest.value(forHTTPHeaderField: "Reallm-App-Key") == "proj-key")
    let attestBody = try JSONSerialization.jsonObject(with: attest.httpBody!) as? [String: String]
    #expect(attestBody?["key_id"] == "abc")
    #expect(attestBody?["challenge"] == "aabb")

    let refresh = try AttestAPI.entreeRequest(
        appKey: "proj-key",
        baseURL: base,
        body: ["challenge": "ccdd"],
        extraHeaders: [
            AttestAPI.keyIDHeader: "key-1",
            AttestAPI.assertionHeader: "assertion-1"
        ]
    )
    #expect(refresh.value(forHTTPHeaderField: "Reallm-App-Key") == "proj-key")
    #expect(refresh.value(forHTTPHeaderField: "Reallm-Key-Id") == "key-1")
    #expect(refresh.value(forHTTPHeaderField: "Reallm-Assertion") == "assertion-1")
}

@Test func entreeTokenDecodesServerPayload() throws {
    let whole = Data(#"{"entree_token":"tok_123","expires_at":"2026-10-23T12:00:00+00:00"}"#.utf8)
    let token = try EntreeToken.decode(from: whole)
    #expect(token.token == "tok_123")
    #expect(token.expiresAt.timeIntervalSince1970 == 1_792_756_800)

    let fractional = Data(#"{"entree_token":"tok_456","expires_at":"2026-10-23T12:00:00.500000+00:00"}"#.utf8)
    let precise = try EntreeToken.decode(from: fractional)
    #expect(precise.token == "tok_456")
    #expect(precise.expiresAt.timeIntervalSince1970 == 1_792_756_800.5)
}

@Test func entreeTokenRefreshesOnlyNearExpiry() {
    let fresh = EntreeToken(token: "a", expiresAt: Date().addingTimeInterval(30))
    let soon = EntreeToken(token: "b", expiresAt: Date().addingTimeInterval(5))
    let expired = EntreeToken(token: "c", expiresAt: Date().addingTimeInterval(-5))
    #expect(!fresh.isExpiringSoon)
    #expect(soon.isExpiringSoon)
    #expect(expired.isExpiringSoon)
}

@Test func freshSixtySecondTokenIsNotExpiringSoon() {
    // Entree tokens live 60 seconds. A 60-second refresh buffer would refresh one immediately.
    let minted = EntreeToken(token: "fresh", expiresAt: Date().addingTimeInterval(60))
    #expect(!minted.isExpiringSoon)
}

@Test func inferenceRouteUsesOriginAndAPIPrefix() {
    let production = InferenceRoute(baseURL: URL(string: "https://api.reallm.dev")!)
    #expect(production.scheme == "https")
    #expect(production.host == "api.reallm.dev")
    #expect(production.port == 443)
    #expect(production.basePath == "/v1")

    let local = InferenceRoute(baseURL: URL(string: "http://127.0.0.1:8000")!)
    #expect(local.scheme == "http")
    #expect(local.host == "127.0.0.1")
    #expect(local.port == 8000)
    #expect(local.basePath == "/v1")

    let prefixed = InferenceRoute(baseURL: URL(string: "https://example.com/proxy")!)
    #expect(prefixed.basePath == "/proxy/v1")
}

@Test func localChatCompletionsURLKeepsSchemeHostAndPort() {
    let local = InferenceRoute(baseURL: URL(string: "http://127.0.0.1:8000")!)
    #expect(local.chatCompletionsURL().absoluteString == "http://127.0.0.1:8000/v1/chat/completions")
    #expect(InferenceRoute.entreeTokenHeader == "Reallm-Entree-Token")

    let prefixed = InferenceRoute(baseURL: URL(string: "http://127.0.0.1:8000/proxy")!)
    #expect(prefixed.chatCompletionsURL().absoluteString == "http://127.0.0.1:8000/proxy/v1/chat/completions")
    #expect(prefixed.port == 8000)
    #expect(prefixed.scheme == "http")
}

@Test func developerTokenIsReadFromTheEnvironment() {
    #expect(DeveloperTokenSource.read(from: ["REALLM_DEVELOPER_TOKEN": "abc123"]) == "abc123")
    #expect(DeveloperTokenSource.read(from: ["REALLM_DEVELOPER_TOKEN": "  abc123\n"]) == "abc123")
    #expect(DeveloperTokenSource.read(from: ["REALLM_DEVELOPER_TOKEN": "   "]) == nil)
    #expect(DeveloperTokenSource.read(from: ["OTHER": "abc123"]) == nil)
}

@Test(arguments: [
    ("https://api.reallm.dev", "https://api.reallm.dev"),
    ("https://api.reallm.dev/", "https://api.reallm.dev"),
    ("https://api.reallm.dev/v1", "https://api.reallm.dev"),
    ("http://127.0.0.1:8000/v1/", "http://127.0.0.1:8000"),
    ("https://example.com/proxy/v1", "https://example.com/proxy"),
    ("https://example.com/v10", "https://example.com/v10"),
])
func baseURLMayEndInV1(base: String, root: String) {
    #expect(ReallmCore.apiRoot(URL(string: base)!).absoluteString == root)
}

@Test func inferenceRouteDoesNotDoubleV1() {
    let route = InferenceRoute(baseURL: URL(string: "https://example.com/proxy/v1/")!)
    #expect(route.basePath == "/proxy/v1")
    #expect(route.chatCompletionsURL().absoluteString == "https://example.com:443/proxy/v1/chat/completions")
}

@Test(arguments: [
    ([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A] as [UInt8], "image/png"),
    ([0xFF, 0xD8, 0xFF, 0xE1], "image/jpeg"),
    ([0x47, 0x49, 0x46, 0x38, 0x39, 0x61], "image/gif"),
    ([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50], "image/webp"),
    ([0x00, 0x01, 0x02], "image/jpeg"),
])
func imageMediaTypeComesFromTheBytes(bytes: [UInt8], mediaType: String) {
    #expect(ImageInput.mediaType(of: Data(bytes)) == mediaType)
}

@Test(arguments: [
    (#"{"error":"counter_replay","detail":"Assertion counter did not increase"}"#,
     ReallmError.rejected(status: 403, code: "counter_replay", message: "Assertion counter did not increase")),
    (#"{"error":"no_provider_configured"}"#,
     ReallmError.rejected(status: 403, code: "no_provider_configured", message: nil)),
    (#"{"error":{"message":"Rate limited","code":429}}"#,
     ReallmError.rejected(status: 403, code: "429", message: "Rate limited")),
    (#"{"error":{"message":"Bad model","type":"invalid_request_error"}}"#,
     ReallmError.rejected(status: 403, code: "invalid_request_error", message: "Bad model")),
    (#"{"detail":"Invalid app key"}"#,
     ReallmError.rejected(status: 403, code: nil, message: "Invalid app key")),
    ("<html>Forbidden</html>",
     ReallmError.rejected(status: 403, code: nil, message: nil)),
])
func errorBodiesBecomeRejections(body: String, expected: ReallmError) {
    #expect(ReallmError.rejected(status: 403, body: Data(body.utf8)) == expected)
}

@Test func errorsDescribeThemselves() {
    #expect(ReallmError.rejected(status: 403, code: "no_provider_configured", message: nil).localizedDescription
        == "The Reallm API refused the request (HTTP 403, no_provider_configured).")
    #expect(ReallmError.notConfigured.localizedDescription.contains("Reallm.configure"))
    #expect(ReallmError.appAttestUnavailable.localizedDescription.contains("REALLM_DEVELOPER_TOKEN"))
}
