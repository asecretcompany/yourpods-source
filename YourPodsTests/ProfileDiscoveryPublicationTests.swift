import SwiftData
import XCTest
@testable import YourPods

@MainActor
final class ProfileDiscoveryPublicationTests: XCTestCase {
    /// Retiring on an ordinary switch, omitting retirement on an edit/removal, or deleting user data fails this table.
    func test_profileChangesRetireOnlyReboundOrRemovedOwner_andSwitchPreservesDormantWork() async throws {
        for mode in ["switch", "active-edit", "inactive-edit", "active-delete", "inactive-delete", "display-edit"] {
            let fixture = try DiscoveryProfileFixture()
            defer { fixture.remove() }
            try await fixture.seed()
            let lease = try XCTUnwrap(fixture.manager.captureDiscoveryLease())
            let beforeA = try fixture.pendingData(profile: fixture.a)
            let beforeB = try fixture.pendingData(profile: fixture.b)
            var candidate = [fixture.a, fixture.b]
            var activeID: String? = fixture.a.id
            var retiring: Set<String> = []
            switch mode {
            case "switch": activeID = fixture.b.id
            case "active-edit":
                candidate[0].baseUrl = "https://edited-a.example.test"
                candidate[0].username = "listener"
                retiring.insert(fixture.owner(fixture.a))
            case "inactive-edit":
                candidate[1].baseUrl = "https://edited-b.example.test"
                candidate[1].username = "listener"
                retiring.insert(fixture.owner(fixture.b))
            case "active-delete":
                candidate.removeFirst()
                activeID = fixture.b.id
                retiring.insert(fixture.owner(fixture.a))
            case "inactive-delete":
                candidate.removeLast()
                retiring.insert(fixture.owner(fixture.b))
            default: candidate[0].name = "Renamed Vault"
            }
            let target = candidate.first { $0.id == activeID }
            let data = try JSONEncoder().encode(candidate)
            try await fixture.manager.withDiscoveryBindingPublication(profile: target,
                activeProfileID: activeID, client: nil, retiringOwners: retiring) {
                fixture.defaults.set(data, forKey: "serverProfiles")
                fixture.settings.activeProfileId = activeID
                fixture.manager.switchActiveProfile(to: activeID)
                fixture.manager.setSyncClient(nil, deviceId: target?.deviceId ?? "local")
            }
            XCTAssertEqual(ServerProfile.loadSaved(from: fixture.defaults), candidate, mode)
            XCTAssertEqual(fixture.settings.activeProfileId, activeID, mode)
            XCTAssertEqual(try fixture.pendingData(profile: fixture.a),
                retiring.contains(fixture.owner(fixture.a)) ? nil : beforeA, mode)
            XCTAssertEqual(try fixture.pendingData(profile: fixture.b),
                retiring.contains(fixture.owner(fixture.b)) ? nil : beforeB, mode)
            let current = try XCTUnwrap(fixture.manager.captureDiscoveryLease())
            let unchangedActive = ["inactive-edit", "inactive-delete", "display-edit"].contains(mode)
            XCTAssertEqual(current == lease, unchangedActive, mode)
            try fixture.assertLocalDataPreserved()
        }
    }

    /// Publication must join cancelled/superseded preparation even when only an inactive owner changes.
    func test_profilePublicationWaitsForRetirement_andFailureOrCancellationLeavesBindingVisible() async throws {
        for mode in ["commit", "probe-refusal", "active-cancel", "active-supersede", "inactive-cancel", "inactive-supersede", "inactive-same-owner-supersede"] {
            let inactive = mode.hasPrefix("inactive")
            let superseded = mode.hasSuffix("supersede")
            let sameOwnerReplacement = mode == "inactive-same-owner-supersede"
            let gate = DownloadTestGate()
            let entered = mode == "probe-refusal" ? nil : expectation(description: "retirement entered \(mode)")
            let fixture = try DiscoveryProfileFixture(healthy: mode != "probe-refusal", willCommit: {
                entered?.fulfill()
                await gate.wait()
            })
            defer { fixture.remove() }
            try await fixture.seed()
            let oldLease = try XCTUnwrap(fixture.manager.captureDiscoveryLease())
            let saved = try XCTUnwrap(fixture.defaults.data(forKey: "serverProfiles"))
            let original = inactive ? fixture.b : fixture.a
            let pending = try fixture.pendingData(profile: original)
            var changed = original
            changed.baseUrl = "https://edited.example.test"
            changed.username = "listener"
            let candidate = inactive ? [fixture.a, changed] : [changed, fixture.b]
            let data = try JSONEncoder().encode(candidate)
            let target = inactive ? fixture.a : changed
            let operation = Task {
                try await fixture.manager.withDiscoveryBindingPublication(profile: target,
                    activeProfileID: target.id, client: nil, retiringOwners: [fixture.owner(original)]) {
                    fixture.defaults.set(data, forKey: "serverProfiles")
                    fixture.manager.setSyncClient(nil, deviceId: target.deviceId)
                }
            }
            var replacement: Task<Void, Error>?
            var replacementPublications = 0
            let replacementProfile = sameOwnerReplacement ? fixture.a : fixture.b
            if let entered {
                let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
                XCTAssertEqual(reached, .completed, "actual retirement must enter before publication: \(mode)")
                XCTAssertEqual(fixture.defaults.data(forKey: "serverProfiles"), saved,
                    "saved identity stays old while retirement is parked: \(mode)")
                XCTAssertEqual(fixture.settings.activeProfileId, fixture.a.id)
                XCTAssertEqual(fixture.manager.captureDiscoveryLease(), inactive ? oldLease : nil,
                    "inactive edit preserves active admission; active rebind closes it")
                if superseded {
                    let requested = expectation(description: "replacement publication entered")
                    fixture.manager.discoveryCoordinator.publicationRequested = { _ in requested.fulfill() }
                    replacement = Task {
                        _ = try await fixture.manager.withDiscoveryBindingPublication(profile: replacementProfile,
                            activeProfileID: replacementProfile.id, client: nil) {
                            replacementPublications += 1
                            fixture.settings.activeProfileId = replacementProfile.id
                            fixture.manager.switchActiveProfile(to: replacementProfile.id)
                            fixture.manager.setSyncClient(nil, deviceId: replacementProfile.deviceId)
                        }
                    }
                    let asked = await XCTWaiter.fulfillment(of: [requested], timeout: 2)
                    XCTAssertEqual(asked, .completed)
                    XCTAssertEqual(replacementPublications, 0,
                        "same-owner fast path must also join an entered inactive-owner preparation")
                    XCTAssertEqual(fixture.settings.activeProfileId, fixture.a.id,
                        "replacement must join entered preparation before it publishes: \(mode)")
                } else if mode.hasSuffix("cancel") { operation.cancel() }
            }
            await gate.open()
            let outcome = await operation.result
            if mode == "commit" {
                guard case .success = outcome else { XCTFail("retirement should commit"); continue }
                XCTAssertEqual(ServerProfile.loadSaved(from: fixture.defaults), candidate)
                XCTAssertNil(try fixture.pendingData(profile: original))
                XCTAssertNotEqual(fixture.manager.captureDiscoveryLease(), oldLease)
            } else {
                guard case .failure = outcome else {
                    XCTFail("refused/cancelled/superseded retirement must fail: \(mode)")
                    _ = try? await replacement?.value
                    continue
                }
                _ = try await replacement?.value
                XCTAssertEqual(fixture.defaults.data(forKey: "serverProfiles"), saved)
                XCTAssertEqual(try fixture.pendingData(profile: original), pending)
                if superseded {
                    XCTAssertEqual(replacementPublications, 1, "replacement publishes exactly once after old preparation exits")
                    XCTAssertEqual(fixture.settings.activeProfileId, replacementProfile.id)
                    XCTAssertEqual(fixture.manager.captureDiscoveryLease()?.ownerKey, fixture.owner(replacementProfile))
                    if sameOwnerReplacement {
                        XCTAssertEqual(fixture.manager.captureDiscoveryLease(), oldLease,
                            "superseding an inactive edit with A-to-A publication preserves A's lifetime")
                    }
                } else {
                    XCTAssertEqual(fixture.manager.captureDiscoveryLease(), inactive ? oldLease : nil)
                    // Refusal keeps the old visible binding usable through an explicit retry, never through capture.
                    try await fixture.manager.withDiscoveryBindingPublication(profile: fixture.a,
                        activeProfileID: fixture.a.id, client: nil) {}
                    let retry = try XCTUnwrap(fixture.manager.captureDiscoveryLease())
                    XCTAssertEqual(retry.ownerKey, fixture.owner(fixture.a))
                    XCTAssertEqual(retry == oldLease, inactive)
                }
            }
            try fixture.assertLocalDataPreserved()
        }
    }

}

/// Real isolated settings/model fixture shared by the publisher regressions, with no network startup.
@MainActor
final class DiscoveryProfileFixture {
    let suite = "DiscoveryProfileFixture.\(UUID().uuidString)"
    let defaults: UserDefaults
    let container: ModelContainer
    let settings: SettingsManager
    let manager: PodcastManager
    let a = ServerProfile(id: "discovery-publisher-A-\(UUID().uuidString)", name: "Vault A")
    let b = ServerProfile(id: "discovery-publisher-B-\(UUID().uuidString)", name: "Vault B")

    init(healthy: Bool = true, willCommit: (@Sendable () async -> Void)? = nil) throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
        settings = SettingsManager(defaults: defaults)
        manager = PodcastManager(modelContext: container.mainContext,
            storeURLProvider: { nil }, storeHealthCheck: { healthy },
            discoveryRetirementWillCommit: willCommit)
        defaults.set(try JSONEncoder().encode([a, b]), forKey: "serverProfiles")
        settings.activeProfileId = a.id
        manager.settingsManager = settings
        manager.switchActiveProfile(to: a.id)
        manager.setSyncClient(nil, deviceId: a.deviceId)
    }

    func owner(_ profile: ServerProfile) -> String {
        EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
    }

    func seed() async throws {
        let context = container.mainContext
        for profile in [a, b] {
            let podcast = Podcast(url: "https://\(profile.id).example.test/feed.xml", title: profile.name)
            context.insert(podcast)
            let episode = Episode(guid: "shared-guid", title: profile.name,
                audioUrl: "https://cdn.example.test/\(profile.id).mp3", durationSeconds: 900, podcast: podcast)
            episode.listenedSeconds = 321
            episode.isPlayed = true
            episode.isInteracted = true
            episode.isStale = true
            episode.pendingDiscoveryOwnerKey = owner(profile)
            episode.pendingDiscoveryData = try JSONEncoder().encode(PendingEpisodeWork(
                eventID: UUID(), ownerKey: owner(profile), notificationBatchID: UUID()))
            context.insert(episode)
        }
        try context.save()
    }

    func pendingData(profile: ServerProfile) throws -> Data? {
        try ModelContext(container).fetch(FetchDescriptor<Episode>())
            .first { $0.title == profile.name }?.pendingDiscoveryData
    }

    func assertLocalDataPreserved(file: StaticString = #filePath, line: UInt = #line) throws {
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>()), 2, file: file, line: line)
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 2, file: file, line: line)
        for episode in episodes {
            XCTAssertEqual(episode.listenedSeconds, 321, file: file, line: line)
            XCTAssertEqual(episode.durationSeconds, 900, file: file, line: line)
            XCTAssertTrue(episode.isPlayed, file: file, line: line)
            XCTAssertTrue(episode.isInteracted, file: file, line: line)
            XCTAssertTrue(episode.isStale, file: file, line: line)
        }
    }

    func remove() {
        for profile in [a, b] {
            // Only these fixture-owned UUID scopes can have been created by promotion/library loading.
            manager.clearProfileData(profileId: profile.id)
            KeychainHelper.shared.deletePassword(forProfileId: profile.id)
        }
        defaults.removePersistentDomain(forName: suite)
    }
}
