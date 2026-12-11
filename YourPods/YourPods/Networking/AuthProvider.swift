// ─── YourPods Sync ───────────────────────────────────────────────────────
// The AuthProvider protocol and its Firebase implementation are used
// EXCLUSIVELY for YourPods Sync account authentication. They are NOT
// required to build or run the app — Vault Mode (local-only) and gPodder
// sync work without them.
//
// AuthProvider is a protocol so the app can swap Firebase for Supabase
// or any JWT-issuing backend in the future without changing client code.
//
// For up-to-date information on the app source and YourPods Sync
// spec/source, visit: https://opensource.yourpods.app
// ─────────────────────────────────────────────────────────────────────────

import Foundation

/// Abstracts the authentication provider (Firebase, Supabase, etc.).
/// `YourPodsProClient` depends on this protocol, never a concrete auth type.
/// Supports both sign-in and account creation for YourPods Sync.
protocol AuthProvider: Sendable {
    /// Sign in with email + password. Returns a valid JWT (ID token).
    func signIn(email: String, password: String) async throws -> String
    
    /// Create a new account with email + password. Returns a valid JWT (ID token).
    func createUser(email: String, password: String) async throws -> String
    
    /// Get a valid access token (JWT), refreshing if expired.
    /// Call before every API request.
    func getValidToken() async throws -> String

    /// Get an access token, minting a new one from the provider when `forcingRefresh` is true even if the
    /// cached one has not expired by the local clock. `YourPodsProClient` forces one after a server 401.
    func getValidToken(forcingRefresh: Bool) async throws -> String
    
    /// Sign out — clear all stored credentials and session state.
    func signOut() async
    
    /// Whether the user has an active session (stored refresh token).
    var isAuthenticated: Bool { get async }
    
    /// The currently signed-in user's email, if available.
    var currentUserEmail: String? { get async }
}

extension AuthProvider {
    /// Providers with no forced refresh (test doubles) answer with their ordinary token.
    func getValidToken(forcingRefresh: Bool) async throws -> String {
        try await getValidToken()
    }
}

/// Errors from auth operations.
enum AuthProviderError: LocalizedError {
    case notAuthenticated
    case invalidCredentials
    case invalidEmail
    case emailAlreadyInUse
    case networkError(underlying: Error)
    case unknown(message: String)
    
    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return NetworkErrorCopy.authNotSignedIn
        case .invalidCredentials:
            return NetworkErrorCopy.authInvalidCredentials
        case .invalidEmail:
            return NetworkErrorCopy.authInvalidEmail
        case .emailAlreadyInUse:
            return NetworkErrorCopy.authEmailInUse
        case .networkError(let error):
            return NetworkErrorCopy.authNetworkError(error.localizedDescription)
        case .unknown(let message):
            return message
        }
    }
}
