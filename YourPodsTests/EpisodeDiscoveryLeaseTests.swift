import SwiftData
import XCTest
@testable import YourPods

@MainActor
final class EpisodeDiscoveryLeaseTests: XCTestCase {
    private func profile(_ id: String = "A") -> ServerProfile {
        ServerProfile(id: id, name: "Account \(id)", baseUrl: "https://\(id.lowercased()).example.test",
            username: "listener", deviceId: "phone", profileType: .gpodder)
    }

    private func key(_ profile: ServerProfile) -> String {
        EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
    }

    func test_bindingLifetimeRejectsOldLease_afterReturnAndEditedBinding() async throws {
        let a = profile()
        let b = profile("B")
        let coordinator = EpisodeDiscoveryCoordinator()
        let original = try XCTUnwrap(coordinator.capture(ownerKey: key(a)))
        XCTAssertNil(coordinator.capture(ownerKey: key(b)), "capture cannot silently publish a different owner")
        try await coordinator.publish(to: key(b)) {}
        XCTAssertFalse(coordinator.isCurrent(original))
        try await coordinator.publish(to: key(a)) {}
        let returned = try XCTUnwrap(coordinator.capture(ownerKey: key(a)))
        XCTAssertNotEqual(original.generation, returned.generation, "A returning is a new lifetime")
        XCTAssertFalse(coordinator.isCurrent(original), "equal owner strings cannot revive the old operation")
        XCTAssertTrue(coordinator.isCurrent(returned))

        for edit in ["address", "username", "backend", "server-profile", "display", "device", "password"] {
            let coordinator = EpisodeDiscoveryCoordinator()
            let original = try XCTUnwrap(coordinator.capture(ownerKey: key(a)))
            var changed = a
            switch edit {
            case "address": changed.baseUrl = "https://edited.example.test"
            case "username": changed.username = "other-listener"
            case "backend": changed.profileType = .gpodderNet
            case "server-profile": changed.proProfileName = "edited-server-profile"
            case "display": changed.name = "New display label"
            case "device": changed.deviceId = "tablet"
            default: break // Password is deliberately absent from the persisted binding value.
            }
            let changesOwner = ["address", "username", "backend", "server-profile"].contains(edit)
            XCTAssertEqual(key(changed) != key(a), changesOwner, "existing owner fingerprint: \(edit)")
            try await coordinator.publish(to: key(changed)) {}
            let next = try XCTUnwrap(coordinator.capture(ownerKey: key(changed)))
            XCTAssertEqual(coordinator.isCurrent(original), !changesOwner, edit)
            XCTAssertEqual(next.generation == original.generation, !changesOwner, edit)
            XCTAssertEqual(next.ownerKey, key(changed))
        }
    }

    func test_publicationDrainsEnteredCommit_withoutWaitingForUnenteredNetwork() async throws {
        for phase in ["commit", "network", "no-switch"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let coordinator = EpisodeDiscoveryCoordinator()
            let a = key(profile())
            let b = key(profile("B"))
            let lease = try XCTUnwrap(coordinator.capture(ownerKey: a))
            let payload = try DiscoveryLeaseFixtures.payload(fixture, ownerKey: a)
            let gate = DownloadTestGate()
            let entered = expectation(description: "old operation entered \(phase)")
            let store = DownloadSourceMetadataStore(directory: fixture.directory, acceptanceWillCommit: { _ in
                if phase != "network" {
                    entered.fulfill()
                    await gate.wait()
                }
            })
            let effect = Task {
                if phase == "network" {
                    entered.fulfill()
                    await gate.wait()
                }
                return try await coordinator.withCommit(lease) { try await store.acceptRequest(payload) }
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            var visible = a
            var publication: Task<Void, Error>?
            if phase != "no-switch" {
                let requested = expectation(description: "publication requested")
                coordinator.publicationRequested = { _ in requested.fulfill() }
                let published = phase == "network" ? expectation(description: "network does not hold publication") : nil
                publication = Task {
                    _ = try await coordinator.publish(to: b) {
                        visible = b
                        published?.fulfill()
                    }
                }
                let asked = await XCTWaiter.fulfillment(of: [requested], timeout: 2)
                XCTAssertEqual(asked, .completed)
                if phase == "commit" {
                    XCTAssertEqual(visible, a, "old binding stays visible until the entered commit exits")
                    XCTAssertNil(coordinator.capture(ownerKey: a), "retirement closes old admission before publication")
                    XCTAssertNil(coordinator.capture(ownerKey: b), "new admission waits for successful publication")
                } else if let published {
                    let didPublish = await XCTWaiter.fulfillment(of: [published], timeout: 2)
                    XCTAssertEqual(didPublish, .completed, "a network task outside a commit scope cannot hold publication")
                    XCTAssertEqual(visible, b)
                }
            }
            await gate.open()
            _ = try? await effect.value
            _ = try? await publication?.value
            let persisted = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            if phase == "no-switch" {
                XCTAssertEqual(persisted?.payload, payload, "positive control really commits its owner file")
            } else {
                XCTAssertNil(persisted, "a retired operation cannot write its old request after the await")
                XCTAssertEqual(visible, b)
                XCTAssertFalse(coordinator.isCurrent(lease))
            }
        }
    }

    func test_bindingControlsPreservePausedSavedAndProfilelessIdentity_andRejectMismatch() async throws {
        for mode in ["paused", "profileless", "mismatch"] {
            let suite = "EpisodeDiscoveryLeaseTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsManager(defaults: defaults)
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let manager = PodcastManager(modelContext: container.mainContext,
                storeURLProvider: { nil }, storeHealthCheck: { true })
            manager.settingsManager = settings
            let a = profile()
            let address = try XCTUnwrap(a.baseUrl)
            let username = try XCTUnwrap(a.username)
            if mode != "profileless" {
                defaults.set(try JSONEncoder().encode([a]), forKey: "serverProfiles")
                settings.activeProfileId = a.id
            }
            let client = GPodderClient(baseUrl: mode == "mismatch" ? "https://other.example.test" : address,
                username: username, password: "secret-one", deviceId: a.deviceId)
            manager.setSyncClient(client, deviceId: a.deviceId)
            if mode == "mismatch" {
                XCTAssertNil(manager.discoveryOwnerKey)
                XCTAssertNil(manager.captureDiscoveryLease(), "unresolved binding cannot acquire a lease")
                continue
            }
            let original = try XCTUnwrap(manager.captureDiscoveryLease())
            if mode == "profileless" {
                let remoteAddress = await client.baseUrl
                let remoteUsername = await client.username
                let remoteFlavor = await client.flavor
                let expectedOwner = EpisodeDiscoveryOwner.profilelessGPodderKey(
                    baseURL: remoteAddress, username: remoteUsername, flavor: remoteFlavor)
                XCTAssertEqual(original.ownerKey, expectedOwner)
                XCTAssertNotEqual(original.ownerKey, EpisodeDiscoveryOwner.key(profile: nil, activeProfileID: nil))
                let other = GPodderClient(baseUrl: "https://other.example.test", username: "listener",
                    password: "secret-two", deviceId: "tablet")
                XCTAssertNotEqual(manager.discoveryOwnerForBinding(profile: nil, activeProfileID: nil, client: other),
                    original.ownerKey)
            } else {
                XCTAssertEqual(original.ownerKey, key(a))
                let admission = DiscoveryLeaseAdmission()
                manager.syncAdmission = admission
                admission.admit = false
                XCTAssertEqual(manager.reconcileSyncAccess(activeProfile: a, makeClient: { _ in client }), .paused)
                XCTAssertNil(manager.currentSyncClient)
                XCTAssertEqual(manager.captureDiscoveryLease(), original,
                    "admission pause keeps local work in the saved profile lifetime")
                admission.admit = true
                let reconnected = GPodderClient(baseUrl: address, username: username,
                    password: "changed-password", deviceId: "tablet")
                XCTAssertEqual(manager.reconcileSyncAccess(activeProfile: a, makeClient: { _ in reconnected }), .resumed)
                XCTAssertEqual(manager.captureDiscoveryLease(), original,
                    "credential/device-only reconnect does not retire the binding")
            }
        }
    }

    func test_cancelledOrSupersededPublicationCannotPublishAfterDrain() async throws {
        for superseded in [false, true] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let coordinator = EpisodeDiscoveryCoordinator()
            let a = key(profile())
            let b = key(profile("B"))
            let c = key(profile("C"))
            let lease = try XCTUnwrap(coordinator.capture(ownerKey: a))
            let gate = DownloadTestGate()
            let entered = expectation(description: "entered old commit")
            let store = DownloadSourceMetadataStore(directory: fixture.directory, acceptanceWillCommit: { _ in
                entered.fulfill()
                await gate.wait()
            })
            let payload = try DiscoveryLeaseFixtures.payload(fixture, ownerKey: a)
            let effect = Task { try await coordinator.withCommit(lease) { try await store.acceptRequest(payload) } }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed)
            let requestedB = expectation(description: "B requested")
            let requestedC = superseded ? expectation(description: "C requested") : nil
            coordinator.publicationRequested = { owner in
                if owner == b { requestedB.fulfill() }
                if owner == c { requestedC?.fulfill() }
            }
            var publications: [String] = []
            let publishB = Task { try await coordinator.publish(to: b) { publications.append(b) } }
            let askedB = await XCTWaiter.fulfillment(of: [requestedB], timeout: 2)
            XCTAssertEqual(askedB, .completed)
            var publishC: Task<Void, Error>?
            if let requestedC {
                publishC = Task { _ = try await coordinator.publish(to: c) { publications.append(c) } }
                let askedC = await XCTWaiter.fulfillment(of: [requestedC], timeout: 2)
                XCTAssertEqual(askedC, .completed)
            } else { publishB.cancel() }
            XCTAssertTrue(publications.isEmpty, "no binding is published across the held old commit")
            XCTAssertNil(coordinator.capture(ownerKey: a))
            XCTAssertNil(coordinator.capture(ownerKey: b))
            XCTAssertNil(coordinator.capture(ownerKey: c))
            await gate.open()
            _ = try? await effect.value
            _ = try? await publishB.value
            _ = try? await publishC?.value
            XCTAssertEqual(publications, superseded ? [c] : [],
                "B cannot publish after cancellation or after C supersedes its pending request")
            let persisted = try await DownloadSourceMetadataStore(directory: fixture.directory)
                .acceptedRequest(guid: fixture.guid)
            XCTAssertNil(persisted)
            XCTAssertFalse(coordinator.isCurrent(lease))
            if !superseded {
                XCTAssertNil(coordinator.capture(ownerKey: a), "cancelled publication cannot reopen visible old A")
                try await coordinator.publish(to: a) {}
                let replacement = try XCTUnwrap(coordinator.capture(ownerKey: a))
                XCTAssertTrue(coordinator.isCurrent(replacement))
                XCTAssertNotEqual(replacement.generation, lease.generation)
            }
        }
    }
    // MARK: - Restoring the lease a refused publication closed (opt-in; the library move only)

    private struct Refused: Error {}

    /// Off (every caller but the library move): a closure that throws leaves the old owner with no lease, as today.
    func test_aRefusedPublication_leavesTheOldOwnerWithoutALease_whenRestoringIsOff() async throws {
        let coordinator = EpisodeDiscoveryCoordinator()
        let a = key(profile())
        let b = key(profile("B"))
        let original = try XCTUnwrap(coordinator.capture(ownerKey: a))
        do {
            try await coordinator.publish(to: b) { throw Refused() }
            XCTFail("the closure refused")
        } catch is Refused {}
        XCTAssertFalse(coordinator.isCurrent(original))
        XCTAssertNil(coordinator.capture(ownerKey: a), "only a successful publication reopens admission")
        XCTAssertNil(coordinator.capture(ownerKey: b))
    }

    /// On: the same lease the publication closed is current again, before the refusal is rethrown. A cancellation while the
    /// publication waits is the same refusal.
    func test_aRefusedPublication_restoresTheSameLease_whenRestoringIsOn() async throws {
        for refusal in ["closure", "cancelled while waiting"] {
            let fixture = try DownloadSourceFixture()
            defer { fixture.remove() }
            let coordinator = EpisodeDiscoveryCoordinator()
            let a = key(profile())
            let b = key(profile("B"))
            let original = try XCTUnwrap(coordinator.capture(ownerKey: a))
            let gate = DownloadTestGate()
            let entered = expectation(description: "\(refusal): an operation of A entered its commit")
            let held = Task { try await coordinator.withCommit(original) { entered.fulfill(); await gate.wait() } }
            await fulfillment(of: [entered], timeout: 2)
            let requested = expectation(description: "\(refusal): B requested")
            coordinator.publicationRequested = { _ in requested.fulfill() }
            let publication = Task {
                _ = try await coordinator.publish(to: b, restoringLeaseOnRefusal: true) {
                    if refusal == "closure" { throw Refused() }
                }
            }
            await fulfillment(of: [requested], timeout: 2)
            XCTAssertNil(coordinator.capture(ownerKey: a), "\(refusal): closed while the publication waits")
            if refusal != "closure" { publication.cancel() }
            await gate.open()
            _ = try? await held.value
            let result = await publication.result
            if case .success = result { XCTFail("\(refusal): the publication refused") }
            XCTAssertTrue(coordinator.isCurrent(original), "\(refusal): the very lease it closed is current again")
            XCTAssertEqual(coordinator.capture(ownerKey: a), original, "\(refusal)")
            XCTAssertNil(coordinator.capture(ownerKey: b), "\(refusal)")
        }
    }

    /// On, but a newer publication superseded it while it waited: nothing is restored, and the newer one keeps its lease.
    func test_aRefusedPublication_restoresNothing_whenANewerPublicationSupersededIt() async throws {
        let fixture = try DownloadSourceFixture()
        defer { fixture.remove() }
        let coordinator = EpisodeDiscoveryCoordinator()
        let a = key(profile())
        let b = key(profile("B"))
        let c = key(profile("C"))
        let original = try XCTUnwrap(coordinator.capture(ownerKey: a))
        let gate = DownloadTestGate()
        let entered = expectation(description: "an operation of A entered its commit")
        let held = Task { try await coordinator.withCommit(original) { entered.fulfill(); await gate.wait() } }
        await fulfillment(of: [entered], timeout: 2)
        let requestedB = expectation(description: "B requested")
        let requestedC = expectation(description: "C requested")
        coordinator.publicationRequested = { owner in
            if owner == b { requestedB.fulfill() }
            if owner == c { requestedC.fulfill() }
        }
        var published: [String] = []
        let publishB = Task {
            _ = try await coordinator.publish(to: b, restoringLeaseOnRefusal: true) { published.append(b) }
        }
        await fulfillment(of: [requestedB], timeout: 2)
        let publishC = Task { try await coordinator.publish(to: c) { published.append(c) } }
        await fulfillment(of: [requestedC], timeout: 2)
        await gate.open()
        _ = try? await held.value
        let resultB = await publishB.result
        let leaseC = try await publishC.value

        if case .success = resultB { XCTFail("B was superseded") }
        XCTAssertEqual(published, [c])
        XCTAssertFalse(coordinator.isCurrent(original), "nothing restored over the newer publication")
        XCTAssertNil(coordinator.capture(ownerKey: a))
        let current = try XCTUnwrap(leaseC)
        XCTAssertTrue(coordinator.isCurrent(current), "C keeps its own lease")
        XCTAssertEqual(coordinator.capture(ownerKey: c), current)
    }

    func test_listenerSuppressionJoinsOnlyExactSourceAndBlocksMatchingAdmission() async throws {
        let coordinator = EpisodeDiscoveryCoordinator()
        let lease = try XCTUnwrap(coordinator.capture(ownerKey: "owner-A"))
        let exact = EpisodeDiscoveryTarget(episodeID: nil, feedURL: "https://feed.example.test/f",
            episodeGUID: "same-guid", audioURL: "https://cdn.example.test/old.mp3")
        let replacement = EpisodeDiscoveryTarget(episodeID: nil, feedURL: exact.feedURL,
            episodeGUID: exact.episodeGUID, audioURL: "https://cdn.example.test/new.mp3")
        let unrelated = EpisodeDiscoveryTarget(episodeID: nil, feedURL: exact.feedURL,
            episodeGUID: "other-guid", audioURL: "https://cdn.example.test/other.mp3")
        let gate = EventResourceTestGate()
        let effectEntered = expectation(description: "exact automatic effect entered")
        var exactEffectExited = false
        var exactEffectMutated = false
        let exactEffect = Task {
            do {
                try await coordinator.withCommit(lease, resources: [exact]) {
                    effectEntered.fulfill()
                    await gate.wait()
                    defer { exactEffectExited = true }
                    try Task.checkCancellation()
                    exactEffectMutated = true
                }
                return false
            } catch is CancellationError {
                return true
            }
        }
        let reached = await XCTWaiter.fulfillment(of: [effectEntered], timeout: 2)
        XCTAssertEqual(reached, .completed)
        // A different audio source at the same feed/GUID is an independent event.
        var replacementEntered = false
        try await coordinator.withCommit(lease, resources: [replacement]) { replacementEntered = true }
        XCTAssertTrue(replacementEntered)
        let requested = expectation(description: "source suppression installed")
        coordinator.suppressionRequested = { resources in
            if resources.contains(where: { $0.feedURL == exact.feedURL && $0.episodeGUID == exact.episodeGUID }) {
                requested.fulfill()
            }
        }
        let suppressionEntered = expectation(description: "suppression commit starts after exact effect exits")
        let suppression = Task {
            try await coordinator.withSuppression(lease, resources: [exact]) {
                XCTAssertTrue(exactEffectExited, "suppression joins the entered exact-source effect")
                suppressionEntered.fulfill()
            }
        }
        let asked = await XCTWaiter.fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(asked, .completed)
        do {
            try await coordinator.withCommit(lease, resources: [exact]) { XCTFail("matching effects are denied during suppression") }
            XCTFail("matching effect admission should be rejected")
        } catch is CancellationError { }
        try await coordinator.withCommit(lease, resources: [unrelated]) { }
        await gate.open()
        _ = try await exactEffect.value
        _ = try await suppression.value
        let entered = await XCTWaiter.fulfillment(of: [suppressionEntered], timeout: 2)
        XCTAssertEqual(entered, .completed)
        XCTAssertFalse(exactEffectMutated, "cancellation after the held await prevents the automatic mutation")
    }

    func test_feedWideUnsubscribeWildcardJoinsEveryFeedEffectButNotOtherFeed() async throws {
        let coordinator = EpisodeDiscoveryCoordinator()
        let lease = try XCTUnwrap(coordinator.capture(ownerKey: "owner-A"))
        let feed = "https://feed.example.test/f"
        let one = EpisodeDiscoveryTarget(episodeID: nil, feedURL: feed,
            episodeGUID: "one", audioURL: "https://cdn.example.test/one.mp3")
        let two = EpisodeDiscoveryTarget(episodeID: nil, feedURL: feed,
            episodeGUID: "two", audioURL: "https://cdn.example.test/two.mp3")
        let otherFeed = EpisodeDiscoveryTarget(episodeID: nil, feedURL: "https://other.example.test/f",
            episodeGUID: "one", audioURL: "https://cdn.example.test/other.mp3")
        let gate = EventResourceTestGate()
        let enteredOne = expectation(description: "first feed effect")
        let enteredTwo = expectation(description: "second feed effect")
        var exitedOne = false
        var exitedTwo = false
        func parked(_ resource: EpisodeDiscoveryTarget, entered: XCTestExpectation, exited: @escaping () -> Void) -> Task<Bool, Never> {
            Task {
                do {
                    try await coordinator.withCommit(lease, resources: [resource]) {
                        defer { exited() }
                        entered.fulfill()
                        await gate.wait()
                        try Task.checkCancellation()
                    }
                    return false
                } catch is CancellationError {
                    return true
                } catch { return false }
            }
        }
        let first = parked(one, entered: enteredOne) { exitedOne = true }
        let second = parked(two, entered: enteredTwo) { exitedTwo = true }
        let both = await XCTWaiter.fulfillment(of: [enteredOne, enteredTwo], timeout: 2)
        XCTAssertEqual(both, .completed)
        var otherFeedCompleted = false
        try await coordinator.withCommit(lease, resources: [otherFeed]) { otherFeedCompleted = true }
        XCTAssertTrue(otherFeedCompleted)
        let wildcard = EpisodeDiscoveryTarget(episodeID: nil, feedURL: feed, episodeGUID: "", audioURL: nil)
        let requested = expectation(description: "feed wildcard installed")
        coordinator.suppressionRequested = { resources in
            if resources.contains(where: { $0.feedURL == feed && $0.episodeGUID.isEmpty }) { requested.fulfill() }
        }
        let committed = expectation(description: "wildcard store commit after both effects join")
        let suppression = Task {
            try await coordinator.withSuppression(lease, resources: [wildcard]) {
                XCTAssertTrue(exitedOne && exitedTwo)
                committed.fulfill()
            }
        }
        let asked = await XCTWaiter.fulfillment(of: [requested], timeout: 2)
        XCTAssertEqual(asked, .completed)
        await gate.open()
        let firstCancelled = await first.value
        let secondCancelled = await second.value
        XCTAssertTrue(firstCancelled)
        XCTAssertTrue(secondCancelled)
        _ = try await suppression.value
        let didCommit = await XCTWaiter.fulfillment(of: [committed], timeout: 2)
        XCTAssertEqual(didCommit, .completed)
    }
}

@MainActor
private final class DiscoveryLeaseAdmission: SyncAdmission {
    var admit = true
    func admits(_ client: any SyncClient) -> Bool { admit }
    func serverReportedAccountLocked() {}
}

@MainActor
enum DiscoveryLeaseFixtures {
    static func payload(_ fixture: DownloadSourceFixture, ownerKey: String) throws -> DownloadAcceptancePayload {
        let record = DownloadRecord(queueItem: DownloadRecordFixtures.queueItem(fixture.guid,
            podcastUrl: fixture.feed, audioUrl: fixture.audioURL), createdAt: Date())
        return DownloadAcceptancePayload(context: DownloadTaskSourceContext(guid: fixture.guid,
            podcastURL: fixture.feed, originalAudioURL: fixture.audioURL, transferID: UUID()),
            download: record, requestURL: try XCTUnwrap(URL(string: fixture.audioURL)),
            requiresCredentials: false, waiting: .none,
            origin: DownloadDiscoveryOrigin(ownerKey: ownerKey, eventID: UUID()))
    }
}



private actor EventResourceTestGate {
    private var opened = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func open() {
        opened = true
        for continuation in continuations { continuation.resume() }
        continuations.removeAll()
    }
}
