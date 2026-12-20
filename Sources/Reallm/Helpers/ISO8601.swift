//
//  ISO8601.swift
//  Reallm
//

import Foundation

enum ISO8601 {
    /// Parses `2026-10-23T12:00:00Z`, `+00:00` offsets, and fractional seconds.
    /// Django's ``datetime.isoformat()`` includes microseconds only when they are non-zero.
    static func date(from raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        return whole.date(from: raw)
    }

    /// `2026-10-23T12:00:00Z`.
    static func string(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
