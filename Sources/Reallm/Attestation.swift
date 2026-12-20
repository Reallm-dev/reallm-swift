//
//  Attestation.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import CryptoKit
import Foundation
#if canImport(DeviceCheck)
import DeviceCheck
#endif

protocol AppAttestClient: Sendable {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

protocol AttestKeyStoring: Sendable {
    func read(_ account: String) -> String?
    func write(_ account: String, _ value: String) throws
    func delete(_ account: String)
}

struct DeviceCheckAppAttestClient: AppAttestClient {
    var isSupported: Bool {
        #if canImport(DeviceCheck)
        DCAppAttestService.shared.isSupported
        #else
        false
        #endif
    }

    func generateKey() async throws -> String {
        #if canImport(DeviceCheck)
        try await DCAppAttestService.shared.generateKey()
        #else
        throw ReallmError.appAttestUnavailable
        #endif
    }

    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        #if canImport(DeviceCheck)
        try await DCAppAttestService.shared.attestKey(keyId, clientDataHash: clientDataHash)
        #else
        throw ReallmError.appAttestUnavailable
        #endif
    }

    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        #if canImport(DeviceCheck)
        try await DCAppAttestService.shared.generateAssertion(keyId, clientDataHash: clientDataHash)
        #else
        throw ReallmError.appAttestUnavailable
        #endif
    }
}

struct KeychainAttestKeyStore: AttestKeyStoring {
    func read(_ account: String) -> String? { Keychain.read(account) }
    func write(_ account: String, _ value: String) throws { try Keychain.write(account, value) }
    func delete(_ account: String) { Keychain.delete(account) }
}

/// The developer token, for testing where App Attest is unavailable: the Simulator and Macs.
///
/// Developers set `REALLM_DEVELOPER_TOKEN` in their Xcode scheme. Xcode passes it only to
/// processes it launches, so the value never ships inside the app.
enum DeveloperTokenSource {
    static let environmentKey = "REALLM_DEVELOPER_TOKEN"

    /// Debug builds read the process environment. Release builds never look.
    static func fromProcessEnvironment() -> String? {
        #if DEBUG
        read(from: ProcessInfo.processInfo.environment)
        #else
        nil
        #endif
    }

    static func read(from environment: [String: String]) -> String? {
        guard let value = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

/// Issues short-lived "entree" tokens backed by App Attest.
///
/// - First launch: generate an App Attest key, have Apple attest it, and exchange
///   the attestation for a token. The key id is persisted in the Keychain.
/// - Refresh: sign a fresh challenge with the existing key and exchange the
///   assertion for a new token whenever the cached one is near expiry.
/// - Simulator and Mac: App Attest is unavailable, so the developer token is
///   exchanged instead, if one is set.
///
/// An actor so concurrent chat requests share a single in-flight refresh.
actor Attestation {
    private let appKey: String
    private let baseURL: URL
    private let session: URLSession
    private let appAttest: any AppAttestClient
    private let keyStore: any AttestKeyStoring
    private let developerToken: String?

    private var token: EntreeToken?

    static let keyIdAccount = "dev.reallm.attest.keyId"

    init(
        appKey: String,
        baseURL: URL,
        session: URLSession = .shared,
        appAttest: any AppAttestClient = DeviceCheckAppAttestClient(),
        keyStore: any AttestKeyStoring = KeychainAttestKeyStore(),
        developerToken: String? = DeveloperTokenSource.fromProcessEnvironment()
    ) {
        self.appKey = appKey
        self.baseURL = baseURL
        self.session = session
        self.appAttest = appAttest
        self.keyStore = keyStore
        self.developerToken = developerToken
    }

    /// A valid entree token, minting or refreshing one when the cached token is missing or near expiry.
    func entreeToken() async throws -> String {
        if let token, !token.isExpiringSoon { return token.token }
        let fresh = try await mint()
        token = fresh
        return fresh.token
    }

    // MARK: - App Attest flow

    private func mint() async throws -> EntreeToken {
        guard appAttest.isSupported else {
            // Only here, where App Attest is unavailable. A real device attests even with a developer token set.
            guard let developerToken else { throw ReallmError.appAttestUnavailable }
            return try await postEntree(
                body: [:],
                extraHeaders: [AttestAPI.developerTokenHeader: "Bearer \(developerToken)"]
            )
        }

        if let keyId = keyStore.read(Self.keyIdAccount) {
            if let existing = try await tokenFromStoredKey(keyId: keyId) {
                return existing
            }
        }

        let keyId = try await appAttest.generateKey()
        // Record the id immediately: the Secure Enclave key is unreachable without it.
        try keyStore.write(Self.keyIdAccount, keyId)
        do {
            return try await attest(keyId: keyId)
        } catch {
            // A rejected attestation cannot be reused. Transport failures keep the id
            // so the same key can be attested later (Apple will not mint a replacement cheaply).
            if shouldDiscard(error) {
                keyStore.delete(Self.keyIdAccount)
            }
            throw error
        }
    }

    /// Returns a token for the stored key, or `nil` after discarding it so the caller generates a new one.
    private func tokenFromStoredKey(keyId: String) async throws -> EntreeToken? {
        do {
            return try await refresh(keyId: keyId)
        } catch {
            // generateAssertion on a key Apple has not attested yet.
            if isInvalidKey(error) {
                return try await attestOrReplace(keyId: keyId)
            }
            if replacesStoredKey(error) {
                keyStore.delete(Self.keyIdAccount)
                return nil
            }
            throw error
        }
    }

    private func attestOrReplace(keyId: String) async throws -> EntreeToken? {
        do {
            return try await attest(keyId: keyId)
        } catch {
            if isInvalidKey(error) || replacesStoredKey(error) {
                keyStore.delete(Self.keyIdAccount)
                return nil
            }
            if shouldDiscard(error) {
                keyStore.delete(Self.keyIdAccount)
            }
            throw error
        }
    }

    /// First launch: have Apple attest `keyId`, then exchange the attestation for a token.
    /// `/v1/keychain/entree` verifies the attestation and registers the device.
    /// The SDK does not call `/v1/attest/verify`.
    private func attest(keyId: String) async throws -> EntreeToken {
        let challenge = try await challenge()
        let attestation = try await appAttest.attestKey(
            keyId,
            clientDataHash: try AttestAPI.clientDataHash(challengeHex: challenge)
        )
        return try await postEntree(body: [
            "key_id": keyId,
            "attestation": attestation.base64EncodedString(),
            "challenge": challenge
        ])
    }

    /// Refresh: sign a fresh challenge with the existing key and exchange the assertion for a token.
    private func refresh(keyId: String) async throws -> EntreeToken {
        let challenge = try await challenge()
        let assertion = try await appAttest.generateAssertion(
            keyId,
            clientDataHash: try AttestAPI.clientDataHash(challengeHex: challenge)
        )
        return try await postEntree(
            body: ["challenge": challenge],
            extraHeaders: [
                AttestAPI.keyIDHeader: keyId,
                AttestAPI.assertionHeader: assertion.base64EncodedString()
            ]
        )
    }

    private func isInvalidKey(_ error: Error) -> Bool {
        #if canImport(DeviceCheck)
        (error as? DCError)?.code == .invalidKey
        #else
        false
        #endif
    }

    // MARK: - Reallm endpoints

    /// `GET /v1/attest/challenge` → the server's single-use challenge (hex).
    private func challenge() async throws -> String {
        let data = try await send(AttestAPI.challengeRequest(appKey: appKey, baseURL: baseURL))
        guard let body = try? JSONDecoder().decode(Challenge.self, from: data) else {
            throw ReallmError.invalidResponse
        }
        return body.challenge
    }

    /// `POST /v1/keychain/entree` → a fresh entree token.
    private func postEntree(body: [String: String], extraHeaders: [String: String] = [:]) async throws -> EntreeToken {
        let request = try AttestAPI.entreeRequest(
            appKey: appKey,
            baseURL: baseURL,
            body: body,
            extraHeaders: extraHeaders
        )
        let data = try await send(request)
        guard let token = try? EntreeToken.decode(from: data) else { throw ReallmError.invalidResponse }
        return token
    }

    // MARK: - Plumbing

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ReallmError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw ReallmError.rejected(status: http.statusCode, body: data)
        }
        return data
    }

    /// The server has no usable registration for this key, so a new one must be generated.
    private func replacesStoredKey(_ error: Error) -> Bool {
        guard let code = (error as? ReallmError)?.serverCode else { return false }
        switch code {
        case "device_not_found", "signature_invalid":
            return true
        default:
            return false
        }
    }

    /// Server rejected the attestation object itself. Apple will not re-attest this id.
    private func shouldDiscard(_ error: Error) -> Bool {
        (error as? ReallmError)?.serverCode == "invalid_attestation"
    }

    private struct Challenge: Decodable { let challenge: String }
}

enum AttestAPI {
    static let appKeyHeader = "Reallm-App-Key"
    static let keyIDHeader = "Reallm-Key-Id"
    static let assertionHeader = "Reallm-Assertion"
    static let developerTokenHeader = "Reallm-Developer-Token"

    /// `https://api.reallm.dev` + `v1/attest/challenge` → `https://api.reallm.dev/v1/attest/challenge`.
    /// Joined one segment at a time so a `/` is never percent-encoded on older OSes.
    static func url(base: URL, path: String) -> URL {
        path.split(separator: "/").reduce(base) { partial, segment in
            partial.appendingPathComponent(String(segment))
        }
    }

    /// SHA256 of the raw challenge bytes. The server hashes `bytes.fromhex(challenge)`, not the hex text.
    static func clientDataHash(challengeHex: String) throws -> Data {
        // A challenge that is not even-length hex came from a server the SDK cannot talk to.
        guard let raw = Data(hex: challengeHex) else { throw ReallmError.invalidResponse }
        return Data(SHA256.hash(data: raw))
    }

    static func challengeRequest(appKey: String, baseURL: URL) -> URLRequest {
        var request = URLRequest(url: url(base: baseURL, path: "v1/attest/challenge"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(appKey, forHTTPHeaderField: appKeyHeader)
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static func entreeRequest(
        appKey: String,
        baseURL: URL,
        body: [String: String],
        extraHeaders: [String: String] = [:]
    ) throws -> URLRequest {
        var request = URLRequest(url: url(base: baseURL, path: "v1/keychain/entree"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(appKey, forHTTPHeaderField: appKeyHeader)
        for (field, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}

private extension Data {
    /// Decodes an even-length hex string (for example `deadbeef`) into raw bytes.
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = bytes
    }
}
