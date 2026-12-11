import SwiftUI
import XCTest
@testable import YourPods

/// Where the app asks for What's New and News: only on a return to the foreground, in the scene's
/// `.active` branch, cancelled with the foreground sync on `.background`; never at launch, from background refresh or from a sync.
/// The store is built once, in `YourPodsApp.init`, with the gate read from the live settings.
final class AnnouncementWiringTests: XCTestCase {

    private func compact(_ path: String) throws -> [Character] {
        let source = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        return SourceScanning.masked(source).filter { !$0.isWhitespace }
    }

    private static let app = "YourPods/YourPods/YourPodsApp.swift"

    /// The body of the first `{` that follows `marker`, or nil.
    private func block(after marker: String, in text: [Character]) -> String? {
        guard let start = SourceScanning.indices(of: marker, in: text).first,
              let open = text[(start + marker.count - 1)...].firstIndex(of: "{"),
              let close = SourceScanning.matching(text, open: open) else { return nil }
        return String(text[open...close])
    }

    /// A Firebase sign-out that changes no other setting still reaches the card: the auth-state relay tells the settings, whose
    /// `hasSignedInFirebaseUser` the gate reads (`AnnouncementStoreTests.test_aFirebaseSignOut_alone_tellsAReaderOfNews`).
    func test_theAuthStateRelay_tellsTheSettingsOfAFirebaseUserChange() throws {
        let app = try compact(Self.app)
        let relay = try XCTUnwrap(block(after: "letauthStateRelay=UltraAuthStateRelay{", in: app))
        XCTAssertTrue(relay.contains("settings.firebaseUserDidChange()"))
        XCTAssertTrue(relay.contains("ultraAccounts.noteAccountStateChanged()"), "the block found is the relay's")
    }

    /// The production store's gate is `AnnouncementGateInputs.read(from:)` over the app's settings, the same reader the tests
    /// pin, so the `.request` row for `AnnouncementRequests.swift` in `OwnHostCallSiteGuardTests` holds in the app, not just in tests.
    func test_theAppBuildsOneStore_withTheLiveGate() throws {
        let app = String(try compact(Self.app))
        XCTAssertTrue(app.contains("@StateprivatevarannouncementStore:AnnouncementStore"), "held by the app")
        XCTAssertTrue(app.contains("_announcementStore=State(initialValue:AnnouncementStore(gateInputs:{AnnouncementGateInputs.read(from:settings)}"),
                      "built in init with the gate read from the live settings")
        XCTAssertEqual(app.components(separatedBy: "AnnouncementStore(").count - 1, 1, "one store")
        XCTAssertTrue(app.contains("snapshot:{segmentinAnnouncementSnapshot.appSnapshot(forSegment:segment)}"), "with the bundled snapshot")
        XCTAssertTrue(app.contains("appVersion:SettingsManager.bundleMarketingVersion"))
    }

    func test_refreshIsAsked_onlyInTheActiveBranch_andCancelledOnBackground() throws {
        let app = try compact(Self.app)
        let text = String(app)
        XCTAssertEqual(text.components(separatedBy: "announcementStore.appBecameActive()").count - 1, 1, "asked in one place in the app root")
        XCTAssertFalse(text.contains("refreshIfDue"), "only through the store's foreground entry, which holds the one refresh")
        let active = try XCTUnwrap(block(after: "ifnewPhase==.active{", in: app), "the scene's .active branch")
        XCTAssertTrue(active.contains("announcementStore.appBecameActive()"), "asked on .active")
        XCTAssertTrue(active.contains("ultraPurgeRecheck.appBecameActive()"), "the branch found is the foreground one")
        let background = try XCTUnwrap(block(after: "ifcancelInFlightSync{", in: app), "the background cancel")
        XCTAssertTrue(background.contains("announcementStore.appWentToBackground()"), "cancelled where the foreground sync is")
        XCTAssertTrue(background.contains("ultraPurgeRecheck.appWentToBackground()"))
        let handler = try XCTUnwrap(block(after: ".onChange(of:scenePhase,initial:false){", in: app), "the scene-phase handler")
        XCTAssertTrue(handler.hasPrefix("{_,newPhaseinguardlaunchPersistence.allowsLaunchWriterselse{return}"),
                      "behind the launch-writers guard")
        XCTAssertTrue(handler.contains("announcementStore.appBecameActive()"), "the handler found holds the ask")
    }

    func test_backgroundRefreshAndSyncNeverAsk() throws {
        let files = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Services/Sync"])
            .map(\.path) + ["YourPods/YourPods/Services/BackgroundRefreshService.swift", "YourPods/YourPods/Mac/MacBackgroundRefresh.swift"]
        XCTAssertGreaterThan(files.count, 3)
        for path in files {
            let text = String(try compact(path))
            XCTAssertFalse(text.contains("refreshIfDue"), path)
            XCTAssertFalse(text.contains("appBecameActive"), path)
            XCTAssertFalse(text.contains("AnnouncementStore"), path)
        }
    }

    /// The key is optional and nil by default, so a host nobody seeded (a test, a preview) draws no card and asks nothing.
    func test_environmentKey_isNilByDefault_andSeededOnTheMainWindowAndInContentViewsSheet() throws {
        XCTAssertNil(EnvironmentValues().announcementStore)
        let app = String(try compact(Self.app))
        XCTAssertGreaterThanOrEqual(app.components(separatedBy: ".environment(\\.announcementStore,announcementStore)").count - 1, 2,
                                    "the main window and the Mac Settings scene (SceneEnvironmentParityTests holds them equal)")
        let content = String(try compact("YourPods/YourPods/Views/ContentView.swift"))
        XCTAssertTrue(content.contains(".environment(\\.announcementStore,announcementStore)"),
                      "the hidden-destination sheet hosts Settings and Home, which a macOS sheet would leave unseeded")
    }

    /// One production `NavigationState`, and it wires `isOnboardingComplete` (tests and previews rely on the `{ true }` default).
    func test_theOneProductionNavigationState_wiresOnboarding() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods", "YourPodsWatch", "YourPodsWidgets"])
        let constructions = sources.flatMap { file -> [String] in
            let text = SourceScanning.masked(file.text)
            return SourceScanning.indices(of: "NavigationState(", in: text).compactMap { index in
                guard index == 0 || !SourceScanning.isIdentifier(text[index - 1]) else { return nil }
                return "\(file.path):\(SourceScanning.line(of: index, in: text))"
            }
        }
        XCTAssertEqual(constructions.count, 1, "\(constructions)")
        XCTAssertTrue(String(try compact(Self.app)).contains("navState.isOnboardingComplete={settings.hasCompletedOnboarding}"))
    }
}
