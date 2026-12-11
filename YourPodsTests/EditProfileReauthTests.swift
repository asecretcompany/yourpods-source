import XCTest
@testable import YourPods

/// After a Login Flow re-authentication, Save writes the new app password, not the one the sheet loaded (VIEWB-4).
@MainActor
final class EditProfileReauthTests: XCTestCase {
    func test_loginFlowSuccess_replacesTheCredentialsSaveWillWrite() {
        let success = LoginFlowCoordinator.State.success(server: "https://cloud.example", loginName: "bob",
                                                         appPassword: "new-app-pw")
        let after = EditProfileView.credentials(after: success, username: "alice", password: "old-app-pw")
        XCTAssertEqual(after.username, "bob")
        XCTAssertEqual(after.password, "new-app-pw")
        let waiting = EditProfileView.credentials(after: .waitingForBrowser, username: "alice", password: "old-app-pw")
        XCTAssertEqual(waiting.password, "old-app-pw", "nothing changes until the flow succeeds")
    }

    /// The helper only matters if the view applies it: the Login Flow success handler must put the new credentials in
    /// the fields Save writes, before anything else in that handler (construct-scoped to the `.onChange` closure).
    func test_loginFlowSuccessHandler_appliesTheNewCredentialsToWhatSaveWrites() throws {
        let raw = try String(contentsOf: SourceScanning.repoRoot()
            .appendingPathComponent("YourPods/YourPods/Views/ProfileSelectionView.swift"), encoding: .utf8)
        let text = SourceScanning.masked(raw)
        let anchors = SourceScanning.indices(of: ".onChange(of: loginCoordinator.state)", in: text)
        XCTAssertEqual(anchors.count, 1, "one Login Flow success handler in EditProfileView")
        let start = try XCTUnwrap(anchors.first)
        let argsClose = try XCTUnwrap(SourceScanning.matching(text, open: start + ".onChange".count))
        let brace = SourceScanning.skipSpaces(text, argsClose + 1)
        XCTAssertEqual(text[brace], "{")
        let close = try XCTUnwrap(SourceScanning.matching(text, open: brace))
        let handler = String(text[brace...close])
        let assignment = try XCTUnwrap(handler.range(of: "(username, password) = Self.credentials(after: newState"),
                                       "the handler must replace the fields Save writes with the re-auth credentials")
        let keychain = try XCTUnwrap(handler.range(of: "KeychainHelper.shared.save("))
        XCTAssertLessThan(assignment.lowerBound, keychain.lowerBound, "the fields are updated before the Keychain save")
    }
}
