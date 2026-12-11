import XCTest
@testable import YourPods

/// What the Change Password screen says when the server turns a request down.
///
/// The screen refuses a new password under six characters before it sends
/// anything (`canSubmit`), and a string of six or more characters is at least
/// six UTF-8 bytes, so the server's length rule (`len` in bytes) can never be
/// what answers. The one 400 that does arrive is the weak-password rule: the
/// password is too common, or it matches the account's email. Calling that
/// "too short" told people to fix the wrong thing.
@MainActor
final class ChangePasswordErrorCopyTests: XCTestCase {

    // MARK: - The message table

    func test_message_table() {
        let table: [(error: YourPodsProError, expected: String)] = [
            // A 403 here is the current password, not a lapsed subscription.
            (.forbidden, AccountErrorCopy.currentPasswordIncorrect),
            // A 400 here is the weak-password rule, never the length rule.
            (.httpError(400), AccountErrorCopy.passwordTooWeak),
            (.unauthorized, YourPodsProError.unauthorized.userMessage),
            // EDGE: only 400 is special. Every other failure keeps its general wording.
            (.httpError(422), YourPodsProError.httpError(422).userMessage),
            (.serverError(500), YourPodsProError.serverError(500).userMessage),
        ]

        for row in table {
            XCTAssertEqual(
                ChangePasswordErrorCopy.message(for: row.error), row.expected,
                "wrong message for \(row.error)"
            )
        }
    }

    // MARK: - The screen uses the table

    /// A message table the screen does not call is a passing test and an unchanged
    /// screen. `changePassword()` has to ask it, and the retired length sentence
    /// must not come back as an inline assignment.
    func test_changePasswordView_routesItsRejectionsThroughTheTable() throws {
        let source = try PlaybackAndAccountErrorCopyGuardTests.executableLines(
            of: "YourPods/YourPods/Views/ChangePasswordView.swift")

        XCTAssertTrue(
            source.contains("errorMessage = ChangePasswordErrorCopy.message(for: error)"),
            "ChangePasswordView.changePassword() does not read ChangePasswordErrorCopy.message(for:)"
        )
        XCTAssertFalse(
            source.contains("passwordTooShort"),
            "ChangePasswordView still names the retired 'too short' sentence for a server rejection"
        )
    }
}
