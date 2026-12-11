import XCTest
@testable import YourPods

/// A revoked session is "not signed in", not a network error.
///
/// Raw `AuthErrorCode` values (FirebaseAuth `AuthErrors.swift`): userDisabled 17005, userNotFound 17011,
/// invalidUserToken 17017, networkError 17020, userTokenExpired 17021. The test target does not import
/// FirebaseAuth, so the codes are literals.
final class FirebaseAuthErrorMappingTests: XCTestCase {

    func test_tokenFailure_revokedSessionsMapToNotAuthenticated_table() {
        for (code, revoked) in [(17005, true), (17011, true), (17017, true), (17021, true), (17020, false), (17999, false)] {
            switch FirebaseAuthProvider.tokenFailure(NSError(domain: "FIRAuthErrorDomain", code: code)) {
            case .notAuthenticated: XCTAssertTrue(revoked, "code \(code) is transient, not a revoked session")
            case .networkError: XCTAssertFalse(revoked, "code \(code) is a revoked session")
            case let other: XCTFail("code \(code): \(other)")
            }
        }
    }

    /// Sign-up: Firebase rejecting the address is an invalid email. invalidEmail = 17008.
    func test_createUserFailure_invalidEmail_mapsToInvalidEmail() {
        let mapped = FirebaseAuthProvider.createUserFailure(NSError(domain: "FIRAuthErrorDomain", code: 17008))
        guard case .invalidEmail = mapped else { return XCTFail("expected .invalidEmail, got \(mapped)") }
    }
}
