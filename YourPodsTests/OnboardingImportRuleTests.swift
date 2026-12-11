import SwiftData
import XCTest
@testable import YourPods

/// Offer the import step after setup, only when the library is still empty.
final class OnboardingImportRuleTests: XCTestCase {
    func test_shouldOffer_followsTheSpecTable() {
        let cases: [(name: String, finish: SyncSetupFinish, library: Int, offered: Bool)] = [
            ("Vault, empty", .vault, 0, true),
            ("signed in, the account has shows", .connected, 12, false),
            ("signed in, an empty account", .connected, 0, true),
            ("Pro bought during setup, first sync held", .connected, 0, true),
            ("first sync failed offline", .connected, 0, true),
            ("cancelled", .cancelled, 0, false),
            ("Ultra only (never reached in onboarding)", .ultraOnly, 0, false),
        ]
        for c in cases {
            XCTAssertEqual(OnboardingImportRule.shouldOffer(finish: c.finish, libraryCount: c.library), c.offered, c.name)
        }
    }

    /// A file opened during setup is held, then released when sign-in activates the profile, so it is an
    /// open review by the time setup finishes, and an account that already has shows gets no offer. The import step still
    /// has to open and host that review: nothing else shows it, and the root sheet waits for onboarding to end.
    func test_shouldShowImportStep_isTheOfferOrAnImportUnderWay() {
        let cases: [(name: String, offer: Bool, review: Bool, held: Bool, shown: Bool)] = [
            ("the offer alone", true, false, false, true),
            ("nothing waiting, no offer", false, false, false, false),
            ("a populated account, a review already open", false, true, false, true),
            ("a populated account, input still held", false, false, true, true),
            ("the offer, with a review open", true, true, false, true),
            ("the offer, with input held", true, false, true, true),
            ("a review open and input held", false, true, true, true),
        ]
        for c in cases {
            XCTAssertEqual(OnboardingImportRule.shouldShowImportStep(offer: c.offer, hasReview: c.review, hasHeld: c.held),
                           c.shown, c.name)
        }
    }
}

/// Back on onboarding's "Bring your podcasts" returns to "Where should your podcasts live?". The
/// profile setup just made goes first, the way Manage Profiles deletes one, so a second pick doesn't leave the first one
/// behind as an extra profile, wired client and episode-action scope included.
@MainActor
final class OnboardingSetupUndoTests: XCTestCase {
    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var settings: SettingsManager!

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
        settings = SettingsManager()
    }

    override func tearDown() async throws {
        clearDefaults()
        manager = nil
        settings = nil
        container = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["serverProfiles", "activeProfileId"] { UserDefaults.standard.removeObject(forKey: key) }
    }

    private func save(_ profiles: [ServerProfile]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
    }

    /// Makes `profile` active the way setup does: active id, then scope, then client.
    private func activate(_ profile: ServerProfile, client: (any SyncClient)?) {
        settings.activeProfileId = profile.id
        manager.switchActiveProfile(to: profile.id)
        manager.setSyncClient(client, deviceId: profile.deviceId)
    }

    private static let yourPods = ServerProfile(name: "a@b.c", baseUrl: "https://api.example", username: "a@b.c",
                                                deviceId: "yourpodssync", profileType: .yourpodsPro)

    func test_removingTheVaultProfile_leavesNoProfileActive_andNeedsNoSignOut() async throws {
        let other = ServerProfile(name: "kept", baseUrl: "https://g.example", username: "u")
        let vault = ServerProfile(name: "Vault Mode")
        try save([other, vault])
        activate(vault, client: nil)

        let signsOut = try await OnboardingSetupUndo.removeProfile(vault.id, podcastManager: manager, settings: settings)

        XCTAssertEqual(ServerProfile.loadSaved().map(\.id), [other.id], "only the profile setup made goes")
        XCTAssertNil(settings.activeProfileId, "the app is back to no profile, as before setup")
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, "global", "nothing is written to the removed profile's files")
        XCTAssertFalse(signsOut, "a Vault profile has no session")
    }

    func test_removingAConnectedYourPodsProfile_unwiresItsClient_andSignsItsSessionOut() async throws {
        let profile = Self.yourPods
        try save([profile])
        activate(profile, client: QueueFixSpy())
        XCTAssertNotNil(manager.currentSyncClient, "precondition: the account's client is wired")

        let signsOut = try await OnboardingSetupUndo.removeProfile(profile.id, podcastManager: manager, settings: settings)

        XCTAssertTrue(ServerProfile.loadSaved().isEmpty)
        XCTAssertNil(settings.activeProfileId)
        XCTAssertNil(manager.currentSyncClient, "the library no longer syncs against the account just taken away")
        XCTAssertEqual(manager.episodeActionSync.effectiveProfileId, "global")
        XCTAssertTrue(signsOut, "a YourPods profile syncs with Firebase's session, which nothing else uses now")
        manager.episodeActionSync.deleteProfileFiles(forProfileId: profile.id)
    }

    /// Actual undo must retire metadata before removing either an active or inactive saved profile.
    func test_undoWaitsForDiscoveryRetirement_beforeSavedRemovalAndActiveRepair() async throws {
        for inactive in [false, true] {
            let gate = DownloadTestGate()
            let entered = expectation(description: "undo retirement entered \(inactive)")
            let kept = ServerProfile(id: "undo-discovery-kept-\(UUID().uuidString)", name: "Kept Vault")
            let removed = ServerProfile(id: "undo-discovery-removed-\(UUID().uuidString)", name: "Removed Vault")
            try save([kept, removed])
            let local = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            local.mainContext.autosaveEnabled = false
            let owned = PodcastManager(modelContext: local.mainContext, storeURLProvider: { nil },
                storeHealthCheck: { true }, discoveryRetirementWillCommit: {
                    entered.fulfill()
                    await gate.wait()
                })
            defer {
                for profile in [kept, removed] {
                    owned.clearProfileData(profileId: profile.id)
                    KeychainHelper.shared.deletePassword(forProfileId: profile.id)
                }
            }
            owned.settingsManager = settings
            settings.activeProfileId = inactive ? kept.id : removed.id
            owned.switchActiveProfile(to: settings.activeProfileId)
            owned.setSyncClient(nil, deviceId: "local")
            for profile in [kept, removed] {
                let podcast = Podcast(url: "https://\(profile.id).example.test/feed.xml", title: profile.name)
                local.mainContext.insert(podcast)
                let episode = Episode(guid: "shared", title: profile.name, podcast: podcast)
                episode.listenedSeconds = 321
                let owner = EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
                episode.pendingDiscoveryOwnerKey = owner
                episode.pendingDiscoveryData = try JSONEncoder().encode(PendingEpisodeWork(
                    eventID: UUID(), ownerKey: owner, notificationBatchID: UUID()))
                local.mainContext.insert(episode)
            }
            try local.mainContext.save()
            let old = try XCTUnwrap(owned.captureDiscoveryLease())
            let saved = UserDefaults.standard.data(forKey: "serverProfiles")
            let operation = Task {
                try await OnboardingSetupUndo.removeProfile(removed.id, podcastManager: owned, settings: self.settings)
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            XCTAssertEqual(UserDefaults.standard.data(forKey: "serverProfiles"), saved)
            XCTAssertEqual(settings.activeProfileId, inactive ? kept.id : removed.id)
            XCTAssertEqual(owned.captureDiscoveryLease(), inactive ? old : nil)
            await gate.open()
            let signsOut = try await operation.value
            XCTAssertFalse(signsOut)
            XCTAssertEqual(ServerProfile.loadSaved().map(\.id), [kept.id])
            XCTAssertEqual(settings.activeProfileId, inactive ? kept.id : nil)
            let rows = try ModelContext(local).fetch(FetchDescriptor<Episode>())
            XCTAssertEqual(rows.count, 2, "undo retains local episode data")
            XCTAssertNil(rows.first { $0.title == removed.name }?.pendingDiscoveryData)
            XCTAssertNotNil(rows.first { $0.title == kept.name }?.pendingDiscoveryData)
            XCTAssertTrue(rows.allSatisfy { $0.listenedSeconds == 321 })
            XCTAssertEqual(owned.discoveryCoordinator.isCurrent(old), inactive)
        }
    }

    // MARK: - The Ultra-only account

    /// The stored mode and the signed-in Firebase user, as the resolver reads them. The profiles and the active id are read live from
    /// the same storage the undo writes, so a routine that read the mode after the removal would find it absent.
    @MainActor
    private final class UltraWorld {
        var mode: String?
        var signedIn: String? = UltraOnlyWireWorld.email
        var signOuts = 0
    }

    /// The undo of the profile the Ultra-only mode is in effect for retires that account, exactly as deleting it from the profile list
    /// does (`UltraDeviceState.retire`); the undo of any other profile only clears a stored mode that names it, and signs nothing out.
    func test_undo_ofTheUltraOnlyProfile_retiresTheAccount_andOfAnyOtherProfile_onlyForgetsAStaleMode() async throws {
        let yourPods = UltraOnlyWireWorld.yourPods
        let gPodder = UltraOnlyWireWorld.gPodder
        let vault = UltraOnlyWireWorld.vault
        let email = UltraOnlyWireWorld.email
        let sameAccount = ServerProfile(name: "YourPods again", baseUrl: "https://sync.yourpods.app", username: email,
                                        profileType: .yourpodsPro)
        let other = "someone.else@example.com"
        // (signed in) is the Firebase user when the undo runs.
        let rows: [(name: String, saved: [ServerProfile], active: ServerProfile, removed: ServerProfile, mode: String?,
                    signedIn: String?, inEffect: Bool, retired: String?, signOuts: Int, modeAfter: String?, returns: Bool)] = [
            ("the Ultra-only profile, the mode in effect", [gPodder, yourPods], gPodder, yourPods, yourPods.id,
             email, true, email, 1, nil, false),
            ("the Ultra-only profile, a different user signed in", [gPodder, yourPods], gPodder, yourPods, yourPods.id,
             other, true, email, 0, nil, false),
            ("the Ultra-only profile, nobody signed in", [gPodder, yourPods], gPodder, yourPods, yourPods.id,
             nil, true, email, 1, nil, false),
            ("the Ultra-only profile, a YourPods profile of the same account remains", [gPodder, yourPods, sameAccount], gPodder,
             yourPods, yourPods.id, email, true, email, 0, nil, false),
            ("the YourPods profile, the mode stored for it but it is the active one", [yourPods], yourPods, yourPods, yourPods.id,
             email, false, nil, 0, nil, true),
            ("the gPodder profile beside the Ultra-only account", [gPodder, yourPods], gPodder, gPodder, yourPods.id,
             email, true, nil, 0, yourPods.id, false),
            ("Vault, no mode", [vault], vault, vault, nil,
             email, false, nil, 0, nil, false),
        ]
        let liveSettings: SettingsManager = settings
        for row in rows {
            try save(row.saved)
            activate(row.active, client: nil)
            let world = UltraWorld()
            world.mode = row.mode
            world.signedIn = row.signedIn
            let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
                activeProfile: { liveSettings.activeProfileId.flatMap { id in ServerProfile.loadSaved().first { $0.id == id } } },
                savedProfiles: { ServerProfile.loadSaved() },
                ultraOnlyProfileID: { world.mode },
                setUltraOnlyProfileID: { world.mode = $0 },
                wiredClient: { nil },
                signedInEmail: { world.signedIn },
                isAccountLocked: { _ in false },
                makeClient: { _ in nil }))
            let storeRig = try StoreRig(api: { nil })
            defer { storeRig.removeSuite() }
            let played = UltraPlayedOutbox(defaults: storeRig.defaults, account: { email }, isEnabled: { false })
            let votes = UltraVoteBook(defaults: storeRig.defaults, account: { email })
            let unfollows = UltraUnfollowOutbox(defaults: storeRig.defaults, account: { email }, isEnabled: { false })
            let state = UltraDeviceState(parts: UltraDeviceState.Parts(
                accounts: resolver, store: storeRig.store, playedOutbox: { played }, voteBook: votes, unfollowOutbox: unfollows,
                stopRun: {}, dropClipRows: {}, dropCachedFiles: {}))
            // A done mark owed by the YourPods account: retiring the account drops it unsent, so its absence names the account retired.
            played.record(clipId: "ultra-moment:m1", account: email)
            let markKey = "ultraPlayedOutbox_\(email)"
            XCTAssertNotNil(storeRig.defaults.object(forKey: markKey), "precondition: \(row.name)")
            XCTAssertEqual(resolver.ultraOnlyAccount != nil, row.inEffect, "precondition, the mode in effect: \(row.name)")

            let returned = try await OnboardingSetupUndo.removeProfile(
                row.removed.id, podcastManager: manager, settings: settings,
                ultraDeviceState: state, signOut: { world.signOuts += 1 })

            let retired = storeRig.defaults.object(forKey: markKey) == nil ? email : nil
            XCTAssertEqual(retired, row.retired, "the account retired: \(row.name)")
            XCTAssertEqual(world.signOuts, row.signOuts, "the sign-outs: \(row.name)")
            XCTAssertEqual(world.mode, row.modeAfter, "the mode afterwards: \(row.name)")
            XCTAssertEqual(returned, row.returns, "whether the caller still signs out: \(row.name)")
            XCTAssertFalse(ServerProfile.loadSaved().contains { $0.id == row.removed.id }, "the profile is gone: \(row.name)")
            for profile in row.saved {
                manager.clearProfileData(profileId: profile.id)
                KeychainHelper.shared.deletePassword(forProfileId: profile.id)
            }
            clearDefaults()
        }
    }

    /// The one production caller passes both the device state and the sign-out pair: given the device state alone, an undo that must
    /// retire the account would leave it signed in with no profile (`removeProfile` logs an error then).
    func test_theOnlyCaller_passesTheDeviceStateAndTheSignOut() throws {
        let call = "OnboardingSetupUndo.removeProfile("
        var calls: [String] = []
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods", "YourPodsMenuBarKit"]) {
            let code = String(SourceScanning.masked(file.text))
            var from = code.startIndex
            while let found = code.range(of: call, range: from..<code.endIndex) {
                let close = try XCTUnwrap(code[found.upperBound...].firstIndex(of: ")"), "the call is closed")
                calls.append("\(file.path): \(code[found.lowerBound...close])")
                from = found.upperBound
            }
        }
        XCTAssertEqual(calls.count, 1, "one production caller: \(calls)")
        for label in ["ultraDeviceState:", "signOut:"] {
            XCTAssertTrue(calls.first?.contains(label) == true, "the caller passes `\(label)`: \(calls)")
        }
    }

    /// The connector's rule (`SyncSetupConnector.isSavedLiveAccount`): never sign out a session a saved profile syncs with.
    func test_signsOut_onlyForAYourPodsAccountNoRemainingProfileUses() {
        let gpodder = ServerProfile(name: "g", baseUrl: "https://g.example", username: "a@b.c")
        let sameAccount = ServerProfile(name: "A@B.C", baseUrl: "https://api.example", username: "A@B.C",
                                        profileType: .yourpodsPro)
        let otherAccount = ServerProfile(name: "x@y.z", baseUrl: "https://api.example", username: "x@y.z",
                                         profileType: .yourpodsPro)
        let convertedBack = ServerProfile(name: "Vault Mode", username: "a@b.c", profileType: .yourpodsPro)
        let cases: [(name: String, removed: ServerProfile, remaining: [ServerProfile], signsOut: Bool)] = [
            ("Vault", ServerProfile(name: "Vault Mode"), [], false),
            ("gPodder", gpodder, [], false),
            ("YourPods, nothing left", Self.yourPods, [], true),
            ("YourPods, a gPodder profile left with the same username", Self.yourPods, [gpodder], true),
            ("YourPods, another account's profile left", Self.yourPods, [otherAccount], true),
            ("YourPods, a Vault row named for the account left", Self.yourPods, [convertedBack], true),
            ("YourPods, a profile of the same account left", Self.yourPods, [sameAccount], false),
        ]
        for c in cases {
            XCTAssertEqual(OnboardingSetupUndo.signsOut(removing: c.removed, remaining: c.remaining), c.signsOut, c.name)
        }
    }
}
