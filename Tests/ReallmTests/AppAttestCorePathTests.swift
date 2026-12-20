import CryptoKit
import Foundation
import Testing
@testable import Reallm
#if canImport(DeviceCheck)
import DeviceCheck
#endif

/// Tests that touch the process environment, kept apart so they never interleave.
@Suite(.serialized)
struct ProcessEnvironmentTests {
    @Test func configureDoesNotContactTheAPIWhenAppAttestIsUnsupported() async {
        unsetenv(DeveloperTokenSource.environmentKey)
        Reallm.configure(appKey: "proj-key", baseURL: URL(string: "http://127.0.0.1:8000")!)
        // This Mac reports App Attest as unavailable, the same gate the simulator hits.
        await #expect(throws: ReallmError.appAttestUnavailable) {
            try await ReallmCore.current().attestation.entreeToken()
        }
    }

    @Test func chatBeforeConfigureIsNotConfigured() async {
        ReallmCore.configure(nil)
        let chat = Chat(messages: [.user("Hi")], model: "m")

        await #expect(throws: ReallmError.notConfigured) { try await chat.invoke() }
        await #expect(throws: ReallmError.notConfigured) { try await chat.invoke(as: Greeting.self) }
        await #expect(throws: ReallmError.notConfigured) {
            for try await _ in chat.stream() {}
        }
    }

    @Test func debugBuildsReadTheDeveloperTokenFromTheProcessEnvironment() {
        // swift test builds in debug, the same configuration as a developer's Simulator run.
        setenv(DeveloperTokenSource.environmentKey, "from-process-env", 1)
        defer { unsetenv(DeveloperTokenSource.environmentKey) }
        #expect(DeveloperTokenSource.fromProcessEnvironment() == "from-process-env")
    }
}

extension ScriptedHTTPTests {
    @Suite(.serialized)
    struct AppAttestCorePathTests {
        private let origin = URL(string: "http://127.0.0.1:8000")!
        private let challenge = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
        private let nextChallenge = "ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100"

        @Test func unsupportedClientDoesNotCallTheAPI() async {
            ScriptedHTTP.reset()
            let keys = MemoryKeyStore()
            let attestation = makeAttestation(apple: FakeAppAttest(isSupported: false), keys: keys)
            await #expect(throws: ReallmError.appAttestUnavailable) {
                try await attestation.entreeToken()
            }
            #expect(ScriptedHTTP.recorded().isEmpty)
            #expect(keys.read(Attestation.keyIdAccount) == nil)
        }

        @Test func firstLaunchAttestsOverRawChallengeBytesAndSkipsVerify() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(challengeJSON(challenge), entreeJSON(token: "entree-1", lifetime: 60))
            let apple = FakeAppAttest()
            let keys = MemoryKeyStore()
            let attestation = makeAttestation(apple: apple, keys: keys)

            let token = try await attestation.entreeToken()

            #expect(token == "entree-1")
            let requests = ScriptedHTTP.recorded()
            #expect(requests.count == 2)
            let get = requests[0]
            #expect(get.method == "GET")
            #expect(get.url == "http://127.0.0.1:8000/v1/attest/challenge")
            #expect(get.header("Reallm-App-Key") == "proj-key")
            #expect(get.header("Cache-Control") == "no-store")
            #expect(get.header("Reallm-Developer-Token") == nil)
            #expect(get.cachePolicy == .reloadIgnoringLocalCacheData)

            let post = requests[1]
            #expect(post.method == "POST")
            #expect(post.url == "http://127.0.0.1:8000/v1/keychain/entree")
            #expect(post.header("Reallm-App-Key") == "proj-key")
            #expect(post.header("Reallm-Key-Id") == nil)
            #expect(post.header("Reallm-Assertion") == nil)
            #expect(post.header("Reallm-Developer-Token") == nil)
            let body = try jsonObject(post.body)
            #expect(body["key_id"] == "generated-key")
            #expect(body["challenge"] == challenge)
            #expect(body["attestation"] == apple.attestation.base64EncodedString())
            #expect(requests.allSatisfy { !$0.url.contains("attest/verify") })

            let expected = try AttestAPI.clientDataHash(challengeHex: challenge)
            let hexText = Data(SHA256.hash(data: Data(challenge.utf8)))
            #expect(apple.attestedHashes == [expected])
            #expect(apple.attestedHashes.first != hexText)
            #expect(keys.read(Attestation.keyIdAccount) == "generated-key")
            #expect(keys.deleted.isEmpty)
        }

        @Test func freshSixtySecondEntreeTokenIsReused() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(challengeJSON(challenge), entreeJSON(token: "entree-1", lifetime: 60))
            let attestation = makeAttestation(apple: FakeAppAttest(), keys: MemoryKeyStore())

            let first = try await attestation.entreeToken()
            let second = try await attestation.entreeToken()

            #expect(first == "entree-1")
            #expect(second == first)
            #expect(ScriptedHTTP.recorded().count == 2)
        }

        @Test func assertionRefreshSendsKeyIdAssertionAndAppKey() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                challengeJSON(challenge),
                entreeJSON(token: "entree-1", lifetime: 5),
                challengeJSON(nextChallenge),
                entreeJSON(token: "entree-2", lifetime: 60)
            )
            let apple = FakeAppAttest()
            let attestation = makeAttestation(apple: apple, keys: MemoryKeyStore())

            let first = try await attestation.entreeToken()
            let second = try await attestation.entreeToken()

            #expect(first == "entree-1")
            #expect(second == "entree-2")
            let requests = ScriptedHTTP.recorded()
            #expect(requests.count == 4)
            let refresh = requests[3]
            #expect(refresh.method == "POST")
            #expect(refresh.url == "http://127.0.0.1:8000/v1/keychain/entree")
            #expect(refresh.header("Reallm-App-Key") == "proj-key")
            #expect(refresh.header("Reallm-Key-Id") == "generated-key")
            #expect(refresh.header("Reallm-Assertion") == apple.assertion.base64EncodedString())
            #expect(refresh.header("Reallm-Developer-Token") == nil)
            let body = try jsonObject(refresh.body)
            #expect(body["challenge"] == nextChallenge)
            #expect(body["key_id"] == nil)
            #expect(body["attestation"] == nil)
            #expect(requests.allSatisfy { !$0.url.contains("attest/verify") })

            let expected = try AttestAPI.clientDataHash(challengeHex: nextChallenge)
            let hexText = Data(SHA256.hash(data: Data(nextChallenge.utf8)))
            #expect(apple.assertedHashes == [expected])
            #expect(apple.assertedHashes.first != hexText)
        }

        @Test(arguments: [
            (403, "counter_replay"),
            (400, "challenge_expired"),
            (400, "bundle_mismatch"),
            (400, "invalid_assertion"),
            (400, "invalid_attestation"),
            (500, "server_error"),
        ])
        func refreshHTTPErrorKeepsTheStoredKey(status: Int, code: String) async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(challengeJSON(challenge), errorJSON(status: status, code: code))
            let apple = FakeAppAttest()
            let keys = MemoryKeyStore()
            try keys.write(Attestation.keyIdAccount, "stored-key")
            let attestation = makeAttestation(apple: apple, keys: keys)

            await #expect(throws: ReallmError.rejected(status: status, code: code, message: "fixture")) {
                try await attestation.entreeToken()
            }
            #expect(keys.read(Attestation.keyIdAccount) == "stored-key")
            #expect(keys.deleted.isEmpty)
            #expect(apple.generatedKeys.isEmpty)
            #expect(ScriptedHTTP.recorded().allSatisfy { !$0.url.contains("attest/verify") })
        }

        @Test func refreshTransportErrorKeepsTheStoredKey() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(.failure)
            let keys = MemoryKeyStore()
            try keys.write(Attestation.keyIdAccount, "stored-key")
            let apple = FakeAppAttest()
            let attestation = makeAttestation(apple: apple, keys: keys)

            await #expect(throws: URLError.self) {
                try await attestation.entreeToken()
            }
            #expect(keys.read(Attestation.keyIdAccount) == "stored-key")
            #expect(keys.deleted.isEmpty)
            #expect(apple.generatedKeys.isEmpty)
            #expect(apple.assertedHashes.isEmpty)
        }

        @Test(arguments: ["device_not_found", "signature_invalid"])
        func terminalRefreshErrorDropsTheStoredKey(code: String) async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(challengeJSON(challenge), errorJSON(status: 403, code: code))
            let apple = FakeAppAttest()
            apple.generateKeyError = ReallmError.appAttestUnavailable
            let keys = MemoryKeyStore()
            try keys.write(Attestation.keyIdAccount, "stored-key")
            let attestation = makeAttestation(apple: apple, keys: keys)

            await #expect(throws: ReallmError.appAttestUnavailable) {
                try await attestation.entreeToken()
            }
            #expect(keys.read(Attestation.keyIdAccount) == nil)
            #expect(keys.deleted == [Attestation.keyIdAccount])
            #expect(apple.generatedKeys.isEmpty)
        }

        @Test func invalidAttestationDropsTheNewKey() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(challengeJSON(challenge), errorJSON(status: 400, code: "invalid_attestation"))
            let keys = MemoryKeyStore()
            let attestation = makeAttestation(apple: FakeAppAttest(), keys: keys)

            await #expect(throws: ReallmError.rejected(status: 400, code: "invalid_attestation", message: "fixture")) {
                try await attestation.entreeToken()
            }
            #expect(keys.read(Attestation.keyIdAccount) == nil)
            #expect(keys.deleted == [Attestation.keyIdAccount])
        }

        @Test func attestTransportErrorKeepsTheKeyForRetry() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(.failure)
            let apple = FakeAppAttest()
            let keys = MemoryKeyStore()
            let attestation = makeAttestation(apple: apple, keys: keys)

            await #expect(throws: URLError.self) {
                try await attestation.entreeToken()
            }
            #expect(keys.read(Attestation.keyIdAccount) == "generated-key")
            #expect(keys.deleted.isEmpty)
            #expect(apple.attestedHashes.isEmpty)
        }

        #if canImport(DeviceCheck)
        @Test func invalidAppAttestKeyIsAttestedWithoutRotating() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                challengeJSON(challenge),
                challengeJSON(nextChallenge),
                entreeJSON(token: "entree-retry", lifetime: 60)
            )
            let apple = FakeAppAttest()
            apple.assertionError = DCError(.invalidKey)
            let keys = MemoryKeyStore()
            try keys.write(Attestation.keyIdAccount, "stored-key")
            let attestation = makeAttestation(apple: apple, keys: keys)

            let token = try await attestation.entreeToken()

            #expect(token == "entree-retry")
            #expect(keys.read(Attestation.keyIdAccount) == "stored-key")
            #expect(keys.deleted.isEmpty)
            #expect(apple.generatedKeys.isEmpty)
            #expect(apple.attestedKeyIds == ["stored-key"])
            let posted = try jsonObject(ScriptedHTTP.recorded()[2].body)
            #expect(posted["key_id"] == "stored-key")
            #expect(posted["challenge"] == nextChallenge)
            #expect(ScriptedHTTP.recorded().allSatisfy { !$0.url.contains("attest/verify") })
        }
        #endif

        // MARK: - Developer token

        @Test func unsupportedClientExchangesTheDeveloperToken() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(entreeJSON(token: "entree-dev", lifetime: 60))
            let apple = FakeAppAttest(isSupported: false)
            let keys = MemoryKeyStore()
            let attestation = makeAttestation(apple: apple, keys: keys, developerToken: "dev-token-1")

            let token = try await attestation.entreeToken()

            #expect(token == "entree-dev")
            let requests = ScriptedHTTP.recorded()
            #expect(requests.count == 1)
            let post = requests[0]
            #expect(post.method == "POST")
            #expect(post.url == "http://127.0.0.1:8000/v1/keychain/entree")
            #expect(post.header("Reallm-App-Key") == "proj-key")
            #expect(post.header("Reallm-Developer-Token") == "Bearer dev-token-1")
            #expect(post.header("Reallm-Key-Id") == nil)
            #expect(post.header("Reallm-Assertion") == nil)
            #expect(try jsonObject(post.body).isEmpty)
            #expect(apple.generatedKeys.isEmpty)
            #expect(apple.attestedHashes.isEmpty)
            #expect(apple.assertedHashes.isEmpty)
            #expect(keys.read(Attestation.keyIdAccount) == nil)
        }

        @Test func supportedClientAttestsEvenWithADeveloperToken() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(challengeJSON(challenge), entreeJSON(token: "entree-1", lifetime: 60))
            let apple = FakeAppAttest()
            let attestation = makeAttestation(apple: apple, keys: MemoryKeyStore(), developerToken: "dev-token-1")

            _ = try await attestation.entreeToken()

            #expect(ScriptedHTTP.recorded().allSatisfy { $0.header("Reallm-Developer-Token") == nil })
            #expect(apple.generatedKeys == ["generated-key"])
            #expect(apple.attestedHashes.count == 1)
        }

        @Test func developerTokenEntreeTokenIsReusedThenRenewedNearExpiry() async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(
                entreeJSON(token: "entree-1", lifetime: 60),
                entreeJSON(token: "entree-2", lifetime: 5),
                entreeJSON(token: "entree-3", lifetime: 60)
            )
            let attestation = makeAttestation(
                apple: FakeAppAttest(isSupported: false), keys: MemoryKeyStore(), developerToken: "dev-token-1"
            )
            let fresh = try await attestation.entreeToken()
            let reused = try await attestation.entreeToken()
            #expect(fresh == "entree-1")
            #expect(reused == "entree-1")
            #expect(ScriptedHTTP.recorded().count == 1)

            let renewing = makeAttestation(
                apple: FakeAppAttest(isSupported: false), keys: MemoryKeyStore(), developerToken: "dev-token-1"
            )
            let expiring = try await renewing.entreeToken()
            let renewed = try await renewing.entreeToken()
            #expect(expiring == "entree-2")
            #expect(renewed == "entree-3")
            #expect(ScriptedHTTP.recorded().count == 3)
            #expect(ScriptedHTTP.recorded().allSatisfy { $0.header("Reallm-Developer-Token") == "Bearer dev-token-1" })
        }

        @Test(arguments: ["invalid_developer_token", "unattested_not_allowed"])
        func rejectedDeveloperTokenSurfacesTheServerCode(code: String) async throws {
            ScriptedHTTP.reset()
            ScriptedHTTP.enqueue(errorJSON(status: 403, code: code))
            let attestation = makeAttestation(
                apple: FakeAppAttest(isSupported: false), keys: MemoryKeyStore(), developerToken: "revoked"
            )

            await #expect(throws: ReallmError.rejected(status: 403, code: code, message: "fixture")) {
                try await attestation.entreeToken()
            }
        }

        private func makeAttestation(
            apple: FakeAppAttest,
            keys: MemoryKeyStore,
            developerToken: String? = nil
        ) -> Attestation {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ScriptedHTTP.self]
            configuration.urlCache = nil
            return Attestation(
                appKey: "proj-key",
                baseURL: origin,
                session: URLSession(configuration: configuration),
                appAttest: apple,
                keyStore: keys,
                developerToken: developerToken
            )
        }
    }
}

@Structured
private struct Greeting {
    let text: String
}
