//
//  ReallmCore.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

/// What `Reallm.configure` set up: the app key, the API root, and the actor that holds the entree token.
final class ReallmCore: Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var configured: ReallmCore?

    /// The configuration every `Chat` uses.
    static func current() throws -> ReallmCore {
        lock.lock()
        defer { lock.unlock() }
        guard let configured else { throw ReallmError.notConfigured }
        return configured
    }

    static func configure(_ core: ReallmCore?) {
        lock.lock()
        defer { lock.unlock() }
        configured = core
    }

    let appKey: String
    let baseURL: URL
    let session: URLSession
    let attestation: Attestation
    /// What the app last heard about its allowances, kept up to date by every chat response.
    let allowances: AllowanceStore

    init(
        appKey: String,
        baseURL: URL,
        session: URLSession = .shared,
        appAttest: any AppAttestClient = DeviceCheckAppAttestClient(),
        keyStore: any AttestKeyStoring = KeychainAttestKeyStore(),
        developerToken: String? = DeveloperTokenSource.fromProcessEnvironment(),
        allowances: AllowanceStore = .shared
    ) {
        let root = Self.apiRoot(baseURL)
        self.appKey = appKey
        self.baseURL = root
        self.session = session
        self.allowances = allowances
        self.attestation = Attestation(
            appKey: appKey,
            baseURL: root,
            session: session,
            appAttest: appAttest,
            keyStore: keyStore,
            developerToken: developerToken
        )
    }

    /// The SDK adds `/v1` itself, so a base URL that already ends in `/v1` (with or without a
    /// trailing slash) means the same server: `https://api.example.com/v1` → `https://api.example.com`.
    static func apiRoot(_ baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path == "/v1" || path.hasSuffix("/v1") { path.removeLast(3) }
        components.path = path
        return components.url ?? baseURL
    }
}
