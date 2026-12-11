import Foundation
import os

/// Hears a sign-in or sign-out the app's own sign-out sites never see: the Firebase SDK signs a user
/// out by itself when their refresh token is revoked or expires, and nothing then calls `SubscriptionManager.signOut()`, whose hook is
/// how the Ultra account resolver hears of the app's own sign-outs. The app feeds this the auth-state listener's emails
/// (`FirebaseAuthProvider.observeAuthState`) and passes `{ ultraAccounts.noteAccountStateChanged() }` as `onChange`.
///
/// **It only reports.** It never signs anyone out, retires an account or touches the mode. Whatever the change (a sign-out the app
/// itself started, which the resolver then hears twice; a sign-in; another account), the resolver re-reads who is signed in, and does
/// nothing at all while the Ultra-only mode is not in effect.
@MainActor final class UltraAuthStateRelay {
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let onChange: @MainActor () -> Void
    /// Whether the first call (the listener's registration, which Firebase makes with the current user) has been recorded.
    private var hasRecorded = false
    private var lastEmail: String?

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    /// The first call records `email` and fires nothing. Later calls fire `onChange` only when the signed-in user differs from the last
    /// one recorded: the same address in another case or with spaces is the same user (`EntitlementStore.isSameAccount`), and nil
    /// (nobody signed in) differs from every address.
    func authStateChanged(email: String?) {
        defer {
            hasRecorded = true
            lastEmail = email
        }
        guard hasRecorded else {
            Self.logger.debug("⟦ULTRA⟧ auth state: first report recorded, nothing to tell")
            return
        }
        guard !Self.isSameUser(lastEmail, email) else {
            Self.logger.debug("⟦ULTRA⟧ auth state: the same user, nothing to tell")
            return
        }
        Self.logger.notice("⟦ULTRA⟧ auth state: the signed-in user changed, telling the Ultra account")
        onChange()
    }

    private static func isSameUser(_ old: String?, _ new: String?) -> Bool {
        switch (old, new) {
        case (nil, nil): return true
        case let (old?, new): return EntitlementStore.isSameAccount(new, as: old)
        case (nil, _?): return false
        }
    }
}
