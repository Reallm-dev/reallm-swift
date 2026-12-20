//
//  EntreeToken.swift
//  Reallm
//
//  Created by Микита Пустовойт on 8/5/26.
//

import Foundation

struct EntreeToken: Decodable, Sendable {
    let token: String
    let expiresAt: Date

    /// Refresh shortly before the hard expiry so an in-flight request does not race a 60-second token.
    private static let refreshBuffer: TimeInterval = 15

    var isExpiringSoon: Bool {
        expiresAt.timeIntervalSinceNow <= Self.refreshBuffer
    }

    enum CodingKeys: String, CodingKey {
        case token = "entree_token"
        case expiresAt = "expires_at"
    }

    static func decode(from data: Data) throws -> EntreeToken {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = ISO8601.date(from: raw) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "expires_at is not an ISO-8601 timestamp"
                )
            }
            return date
        }
        return try decoder.decode(EntreeToken.self, from: data)
    }
}
