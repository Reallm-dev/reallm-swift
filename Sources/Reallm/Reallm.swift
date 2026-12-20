//
//  Reallm.swift
//  Reallm
//
//  Created by Микита Пустовойт on 5/31/26.
//

import Foundation

public enum Reallm {
    /// Call once, before any `Chat`.
    ///
    /// - Parameters:
    ///   - appKey: The app key from the Reallm console. It ships in your app and is not a secret.
    ///   - baseURL: The Reallm API's address, for example `https://api.reallm.dev`. A trailing `/v1`
    ///     is fine: the SDK adds `/v1` itself either way.
    ///   - automaticUser: Whether to pick up Firebase Auth's signed-in user as `userID` when the
    ///     app hasn't set one. On by default; it does nothing in an app without Firebase.
    ///     An anonymous Firebase user counts as signed out.
    public static func configure(appKey: String,
                                 baseURL: URL = URL(string: "https://api.reallm.dev")!,
                                 automaticUser: Bool = true) {
        Identity.setAutomaticUser(automaticUser)
        ReallmCore.configure(ReallmCore(appKey: appKey, baseURL: baseURL))
    }
}
