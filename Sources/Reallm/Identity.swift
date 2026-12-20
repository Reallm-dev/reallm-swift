//
//  Identity.swift
//  Reallm
//

import Foundation

extension Reallm {
    /// The id your app gives the signed-in person, from its own sign-in; nil when signed out.
    ///
    /// Allowances that count each user count them by this id, across every device they sign in
    /// on. Reallm stores it as sent and never checks it. With Firebase Auth, leave it nil: the
    /// signed-in Firebase user is found by itself (see `configure(appKey:baseURL:automaticUser:)`).
    /// Once set, it wins over Firebase; setting it back to nil goes back to Firebase.
    ///
    /// ```swift
    /// Reallm.userID = try await account.get().id
    /// ```
    ///
    /// Sent with every chat request as `Reallm-User-Id`. The server takes 1 to 128 printable
    /// ASCII characters; an empty string counts as nil. Setting it refreshes every `Allowance`
    /// being watched.
    public static var userID: String? {
        get { Identity.userID }
        set {
            Identity.userID = newValue
            NotificationCenter.default.post(name: Identity.didChange, object: nil)
        }
    }

    /// The plan the person is on, as your app decides it (after its own StoreKit check, say):
    /// a slug from the console's Allowances tab, such as `"pro"`. Nil for none.
    ///
    /// An allowance can give a plan its own amount, or no limit. Reallm never checks purchases.
    /// A plan the project doesn't have gets the allowance's own amount.
    ///
    /// Sent with every chat request as `Reallm-Plan`. An empty string counts as nil. Setting it
    /// refreshes every `Allowance` being watched.
    public static var plan: String? {
        get { Identity.plan }
        set {
            Identity.plan = newValue
            NotificationCenter.default.post(name: Identity.didChange, object: nil)
        }
    }
}

/// Who is using the app and on which plan, as the requests that count toward allowances say it.
enum Identity {
    struct Who: Equatable, Sendable {
        var userID: String?
        var plan: String?
    }

    static let userIDHeader = "Reallm-User-Id"
    static let planHeader = "Reallm-Plan"

    /// Posted when the app sets `Reallm.userID` or `Reallm.plan`, so watched allowances refresh.
    static let didChange = Notification.Name("ReallmIdentityDidChange")

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedUserID: String?
    nonisolated(unsafe) private static var storedPlan: String?
    nonisolated(unsafe) private static var automaticUser = true

    static var userID: String? {
        get { locked { storedUserID } }
        set { locked { storedUserID = newValue.flatMap { $0.isEmpty ? nil : $0 } } }
    }

    static var plan: String? {
        get { locked { storedPlan } }
        set { locked { storedPlan = newValue.flatMap { $0.isEmpty ? nil : $0 } } }
    }

    /// Who the next request is for: `Reallm.userID`, else Firebase Auth's signed-in user when
    /// the automatic pickup is on, and the plan. Read per request, since either can change.
    static func current() -> Who {
        let (userID, plan, automatic) = locked { (storedUserID, storedPlan, automaticUser) }
        // Firebase is asked outside the lock: it does its own locking.
        return Who(userID: userID ?? (automatic ? FirebaseUser.uid() : nil), plan: plan)
    }

    /// Sets `Reallm-User-Id` and `Reallm-Plan` on a chat or allowances request.
    static func apply(_ who: Who, to request: inout URLRequest) {
        if let userID = who.userID { request.setValue(userID, forHTTPHeaderField: userIDHeader) }
        if let plan = who.plan { request.setValue(plan, forHTTPHeaderField: planHeader) }
    }

    /// From `Reallm.configure`: whether to pick up Firebase Auth's user.
    static func setAutomaticUser(_ on: Bool) {
        locked { automaticUser = on }
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    private static func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// Firebase Auth's signed-in user, read through the Objective-C runtime so the SDK needs no
/// Firebase dependency. Without Firebase linked, or before it's configured, there's none.
enum FirebaseUser {
    /// What Firebase Auth posts when a user signs in or out.
    static let authStateDidChange = Notification.Name("FIRAuthStateDidChangeNotification")

    /// The signed-in user's uid. Nil when Firebase isn't linked or configured, when no one is
    /// signed in, and for an anonymous user, whom anyone can make by reinstalling.
    /// The class names are parameters only so tests can stand in for Firebase.
    static func uid(appClass: String = "FIRApp", authClass: String = "FIRAuth") -> String? {
        #if canImport(ObjectiveC)
        typealias BoolGetter = @convention(c) (AnyObject, Selector) -> Bool
        // Never touch Auth before the default app is configured: Firebase would complain.
        guard let app = NSClassFromString(appClass) as? NSObject.Type else { return nil }
        let configured = NSSelectorFromString("isDefaultAppConfigured")
        guard app.responds(to: configured) else { return nil }
        let isConfigured = unsafeBitCast(app.method(for: configured), to: BoolGetter.self)
        guard isConfigured(app, configured) else { return nil }
        guard let auth = NSClassFromString(authClass) as? NSObject.Type else { return nil }
        let authSelector = NSSelectorFromString("auth")
        guard auth.responds(to: authSelector),
              let instance = auth.perform(authSelector)?.takeUnretainedValue() as? NSObject,
              instance.responds(to: NSSelectorFromString("currentUser")),
              let user = instance.value(forKey: "currentUser") as? NSObject,
              user.responds(to: NSSelectorFromString("uid"))
        else { return nil }
        let anonymous = NSSelectorFromString("isAnonymous")
        if user.responds(to: anonymous) {
            let isAnonymous = unsafeBitCast(user.method(for: anonymous), to: BoolGetter.self)
            if isAnonymous(user, anonymous) { return nil }
        }
        guard let uid = user.value(forKey: "uid") as? String, !uid.isEmpty else { return nil }
        return uid
        #else
        return nil
        #endif
    }
}
