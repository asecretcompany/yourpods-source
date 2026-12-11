import XCTest
@testable import YourPods

/// Final review M4 (carry 34): Change Password's completion removes the profile, and has to clean up after it exactly as
/// Delete Profile does. Without `clearProfileData` every per-profile key outlives the profile: the subscription list and
/// pending pushes, and now the per-podcast settings cursor, the group-assignment base and the notes park.
///
/// The completion is a closure inside a SwiftUI view, which a unit test cannot drive, so the call is pinned from the source,
/// the way `ProfileSwitchSyncJoinTests` pins the order in `activateProfile`. What `clearProfileData` removes is pinned by its
/// own tests (`PodcastSettingsDeltaCursorTests`, `NotesLimitParkingTests`, `GroupAssignmentsSyncTests`).
final class ChangePasswordProfileCleanupTests: XCTestCase {

    private func viewSource() throws -> String {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.appendPathComponent("YourPods/YourPods/Views/ProfileSelectionView.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text from `marker` to the first `dismiss()` after it: the body of one completion.
    private func completion(startingAt marker: String, in source: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: marker), "\(marker) moved: update this guard")
        let rest = source[start.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "dismiss()"), "no dismiss() after \(marker)")
        return String(rest[..<end.upperBound])
    }

    func test_remoteChangeRecoveryOwnsTheActualServerAndLocalCleanupRoutes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cases = [
            ("Views/ChangePasswordView.swift", "try await proClient.changePassword(", "try await onPasswordChanged?()"),
            ("Views/ProfileSelectionView.swift", "try await proClient.deleteAccount(", "try await onRemove(profile.id, true)")
        ]
        for (path, remoteCall, localCall) in cases {
            let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/" + path), encoding: .utf8)
            XCTAssertTrue(source.contains("@State private var accountCleanup = AccountProfileCleanup()"),
                "the screen must retain remote success after the alert dismisses: \(path)")
            for (boundary, actualCall) in [("try await accountCleanup.performRemote", remoteCall),
                                            ("try await accountCleanup.finishLocal", localCall)] {
                guard let start = source.range(of: boundary),
                      let opening = source[start.upperBound...].firstIndex(of: "{") else {
                    XCTFail("missing actual recovery boundary \(boundary) in \(path)")
                    continue
                }
                var depth = 0
                var end: String.Index?
                for index in source[opening...].indices {
                    if source[index] == "{" { depth += 1 }
                    if source[index] == "}" { depth -= 1 }
                    if depth == 0 { end = index; break }
                }
                let closing = try XCTUnwrap(end)
                XCTAssertTrue(source[opening..<closing].contains(actualCall),
                    "the real effect, not an unused helper, must belong to the recovery phase")
            }
            XCTAssertTrue(source.contains("if accountCleanup.needsLocalCleanup"),
                "remote success with a failed local receipt must expose local-only recovery")
            XCTAssertTrue(source.contains("Button(\"Retry\")"), "local cleanup failure needs an actionable retry")
        }
    }

    func test_changePasswordCompletion_runsTheSameCleanupAsDeleteProfile() throws {
        let source = try viewSource()
        let changePassword = try completion(startingAt: "ChangePasswordView(profile: profile) {", in: source)
        let deleteProfile = try completion(startingAt: "private func deleteProfile() async {", in: source)

        for (route, name) in [(deleteProfile, "Delete Profile"), (changePassword, "Change Password")] {
            let remove = try XCTUnwrap(route.range(of: "try await onRemove(profile.id, false)"),
                "\(name) must await the parent's shared cleanup")
            let dismiss = try XCTUnwrap(route.range(of: "dismiss()"))
            XCTAssertLessThan(remove.lowerBound, dismiss.lowerBound, "cleanup precedes acknowledgement")
        }
        let callback = try XCTUnwrap(source.range(of: "onRemove: { id, keepTranslations in"))
        let delegated = try XCTUnwrap(source.range(of: "try await removeProfiles([id], keepingPushedTranslations: keepTranslations)",
            range: callback.upperBound..<source.endIndex))
        XCTAssertLessThan(callback.lowerBound, delegated.lowerBound)
        let helper = try XCTUnwrap(source.range(of: "private func removeProfiles("))
        let helperEnd = try XCTUnwrap(source.range(of: "private func loadProfiles(", range: helper.upperBound..<source.endIndex))
        let body = source[helper.upperBound..<helperEnd.lowerBound]
        let boundary = try XCTUnwrap(body.range(of: "try await podcastManager.withDiscoveryBindingPublication("))
        let password = try XCTUnwrap(body.range(of: "KeychainHelper.shared.deletePassword(forProfileId: profile.id)"))
        let clear = try XCTUnwrap(body.range(of: "podcastManager.clearProfileData(profileId: profile.id, keepingPushedTranslations: keepingPushedTranslations)"))
        let save = try XCTUnwrap(body.range(of: "UserDefaults.standard.set(encoded, forKey: \"serverProfiles\")"))
        XCTAssertLessThan(boundary.lowerBound, password.lowerBound)
        XCTAssertLessThan(password.lowerBound, clear.lowerBound)
        XCTAssertLessThan(clear.lowerBound, save.lowerBound, "scoped cleanup runs before saved removal")

    }
}
