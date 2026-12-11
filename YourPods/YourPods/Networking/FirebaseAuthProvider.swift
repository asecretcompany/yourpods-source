// ─── YourPods Sync ───────────────────────────────────────────────────────
// Firebase Auth is used EXCLUSIVELY for YourPods Sync account
// authentication. It is NOT required to build or run the app —
// Vault Mode (local-only) and gPodder sync work without it.
//
// This is the concrete AuthProvider implementation that wraps the
// Firebase iOS SDK. The app can swap this for SupabaseAuthProvider
// or any other JWT-issuing backend without changing client code.
//
// For up-to-date information on the app source and YourPods Sync
// spec/source, visit: https://opensource.yourpods.app
// ─────────────────────────────────────────────────────────────────────────

import Foundation
import FirebaseCore
import FirebaseAuth
import os


/// Concrete `AuthProvider` backed by the Firebase iOS SDK.
///
/// Firebase handles token caching, automatic refresh, and Keychain persistence
/// internally. This class simply bridges the SDK calls into the `AuthProvider`
/// protocol that `YourPodsProClient` uses.
///
/// Thread safety: all Firebase Auth methods are internally thread-safe.
/// The `@unchecked Sendable` conformance reflects that the underlying
/// `Auth` singleton manages its own synchronization.
// Concurrency-safety: no mutable state of its own; the only stored property is `let logger`
// (os.Logger). All auth state lives in the Firebase `Auth.auth()` singleton, which the SDK
// synchronizes internally, so there is nothing here for two threads to race on.
final class FirebaseAuthProvider: AuthProvider, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.yourpods", category: "FirebaseAuth")
    
    // MARK: - Firebase availability guard
    
    /// `true` if `FirebaseApp.configure()` has been called (i.e. GoogleService-Info.plist
    /// is present in the bundle). If `false`, all Auth calls would assert-crash.
    private static var isConfigured: Bool { FirebaseApp.app() != nil }
    
    private func requireConfigured() throws {
        guard Self.isConfigured else {
            logger.error("FirebaseApp not configured — GoogleService-Info.plist missing from bundle")
            throw AuthProviderError.unknown(
                message: NetworkErrorCopy.authUnavailableInBuild
            )
        }
    }
    
    // MARK: - AuthProvider
    
    var isAuthenticated: Bool {
        guard Self.isConfigured else { return false }
        return Auth.auth().currentUser != nil
    }
    
    /// Current Firebase identity, guarded for builds without Firebase configuration.
    var currentUserID: String? {
        guard Self.isConfigured else { return nil }
        return Auth.auth().currentUser?.uid
    }

    var currentUserEmail: String? {
        guard Self.isConfigured else { return nil }
        return Auth.auth().currentUser?.email
    }
    
    func signIn(email: String, password: String) async throws -> String {
        try requireConfigured()
        guard EmailValidator.isValid(email) else {
            logger.error("Sign-in rejected: invalid email format")
            throw AuthProviderError.invalidEmail
        }
        do {
            let result = try await Auth.auth().signIn(withEmail: email, password: password)
            let token = try await result.user.getIDToken()
            logger.info("Firebase sign-in successful for \(email, privacy: .private)")
            return token
        } catch let error as NSError {
            logger.error("Firebase sign-in failed: \(error.localizedDescription)")
            
            // Map Firebase error codes to our domain errors
            switch error.code {
            case AuthErrorCode.wrongPassword.rawValue,
                 AuthErrorCode.userNotFound.rawValue,
                 AuthErrorCode.invalidEmail.rawValue,
                 AuthErrorCode.invalidCredential.rawValue:
                throw AuthProviderError.invalidCredentials
            case AuthErrorCode.networkError.rawValue:
                throw AuthProviderError.networkError(underlying: error)
            default:
                throw AuthProviderError.unknown(message: error.localizedDescription)
            }
        }
    }
    
    func createUser(email: String, password: String) async throws -> String {
        try requireConfigured()
        guard EmailValidator.isValid(email) else {
            logger.error("Account creation rejected: invalid email format")
            throw AuthProviderError.invalidEmail
        }
        do {
            let result = try await Auth.auth().createUser(withEmail: email, password: password)
            let token = try await result.user.getIDToken()
            logger.info("Firebase account created for \(email, privacy: .private)")
            return token
        } catch let error as NSError {
            logger.error("Firebase account creation failed: \(error.localizedDescription)")
            throw Self.createUserFailure(error)
        }
    }

    /// Maps a failed `createUser`. Unlike `signIn`, an `invalidEmail` here names the email: no password is at fault.
    static func createUserFailure(_ error: NSError) -> AuthProviderError {
        switch error.code {
        case AuthErrorCode.emailAlreadyInUse.rawValue:
            return .emailAlreadyInUse
        case AuthErrorCode.invalidEmail.rawValue:
            return .invalidEmail
        case AuthErrorCode.weakPassword.rawValue:
            return .unknown(message: NetworkErrorCopy.authWeakPassword)
        case AuthErrorCode.networkError.rawValue:
            return .networkError(underlying: error)
        default:
            return .unknown(message: error.localizedDescription)
        }
    }
    
    /// Classifies a failed `getIDToken()`. A disabled, deleted or revoked account, or a refresh token the
    /// server no longer honours, is a session that will not come back by retrying: `.notAuthenticated`, which
    /// `YourPodsProClient` reports as `.unauthorized`. Anything else (offline, a timeout) stays a network error.
    static func tokenFailure(_ error: Error) -> AuthProviderError {
        let nsError = error as NSError
        let revokedCodes = [AuthErrorCode.userDisabled.rawValue, AuthErrorCode.userNotFound.rawValue,
                            AuthErrorCode.invalidUserToken.rawValue, AuthErrorCode.userTokenExpired.rawValue]
        if nsError.domain == AuthErrors.domain, revokedCodes.contains(nsError.code) {
            return .notAuthenticated
        }
        return .networkError(underlying: error)
    }

    func getValidToken() async throws -> String {
        try await getValidToken(forcingRefresh: false)
    }

    /// `forcingRefresh: false` returns the SDK's cached token while its local-clock expiry check passes, or
    /// silently refreshes an expired one (1 h TTL). `true` mints a new token regardless: the Pro client asks for
    /// one after the server answers 401 to a token the SDK still trusts (a device clock behind, for example).
    func getValidToken(forcingRefresh: Bool) async throws -> String {
        try requireConfigured()
        guard let user = Auth.auth().currentUser else {
            logger.warning("getValidToken called but no current user")
            throw AuthProviderError.notAuthenticated
        }
        
        do {
            let token = try await user.getIDToken(forcingRefresh: forcingRefresh)
            return token
        } catch {
            let failure = Self.tokenFailure(error)
            logger.error("Token refresh failed (\((error as NSError).code), forced: \(forcingRefresh)): \(error.localizedDescription) → \(String(describing: failure))")
            throw failure
        }
    }
    
    /// Calls `onChange` with the signed-in user's email (nil when signed out) now and at every change, including a sign-out the SDK
    /// forces itself (a revoked or expired refresh token), which passes none of the app's own sign-out sites. Firebase calls it
    /// asynchronously on the main thread, the first time right after registering. Keep the token: it is what unregisters the listener.
    ///
    /// Without `FirebaseApp.configure()` (no `GoogleService-Info.plist`) nobody can be signed in, and `Auth.auth()` would trap: nothing
    /// is registered, `onChange` hears nil once, and the token is inert.
    static func observeAuthState(_ onChange: @escaping @Sendable (String?) -> Void) -> any NSObjectProtocol {
        guard isConfigured else {
            Logger(subsystem: "com.yourpods", category: "FirebaseAuth")
                .info("FirebaseApp not configured: no auth-state listener registered")
            onChange(nil)
            return NSObject()
        }
        // `@Sendable`: the SDK's block is not Sendable-annotated.
        return Auth.auth().addStateDidChangeListener { @Sendable _, user in
            onChange(user?.email)
        }
    }

    func signOut() async {
        guard Self.isConfigured else { return }
        do {
            try Auth.auth().signOut()
            logger.info("Firebase sign-out successful")
        } catch {
            // Log and continue — never crash the player
            logger.error("Firebase sign-out failed: \(error.localizedDescription)")
        }
    }
}
