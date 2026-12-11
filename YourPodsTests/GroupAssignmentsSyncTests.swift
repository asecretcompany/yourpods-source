import XCTest
import SwiftData
@testable import YourPods

/// Pro group membership sync (assignments: the second writer).
///
/// Which folder a show is in syncs pull → merge → push inside `syncGroupsPushThenPull`, after the groups pull. Every test
/// drives that entry point with a spy client and two subscribed shows, `a` and `b`, with the groups `S1` and `S2` held
/// locally. `S1`/`S2` are never named by the spy's groups pull, so the groups step adopts nothing and only the assignment
/// step moves a show.
@MainActor
final class GroupAssignmentsSyncTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var profileName = ""
    private var localProfileId = ""
    private var podcastA: Podcast!
    private var podcastB: Podcast!
    private var extraDefaultsKeys: [String] = []

    private let urlA = "https://a.example.com/feed.xml"
    private let urlB = "https://b.example.com/feed.xml"

    override func setUp() async throws {
        try await super.setUp()
        let suffix = UUID().uuidString
        profileName = "wire-assign-\(suffix)"
        localProfileId = "local-assign-\(suffix)"
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        UserDefaults.standard.set(localProfileId, forKey: "activeProfileId")
        PodcastGroup.saveGroups([PodcastGroup(id: "S1", name: "One", sortOrder: 0),
                                 PodcastGroup(id: "S2", name: "Two", sortOrder: 1)], forProfileId: localProfileId)
        podcastA = try subscribe(urlA)
        podcastB = try subscribe(urlB)
    }

    override func tearDown() async throws {
        removeProfileKeys(profileName: profileName, localProfileId: localProfileId)
        for key in extraDefaultsKeys { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.removeObject(forKey: "activeProfileId")
        podcastA = nil
        podcastB = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func subscribe(_ url: String) throws -> Podcast {
        let podcast = Podcast(url: url, title: url)
        context.insert(podcast)
        try context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    private func removeProfileKeys(profileName: String, localProfileId: String) {
        let defaults = UserDefaults.standard
        for key in ["podcastGroups_\(localProfileId)", "subscriptionUrls_\(localProfileId)",
                    "groupsBase_\(profileName)", "groupsPullCompleted_\(profileName)", "groupsVersion_\(profileName)",
                    "groupsDeliberatelyEmptied_\(localProfileId)", baseKey(profileName: profileName, localProfileId: localProfileId),
                    flagKey(localProfileId: localProfileId), "automaticGroupAssignments_\(localProfileId)",
                    "groupsSeenFromServer_\(localProfileId)_\(profileName)", "automaticGroupFolders_\(localProfileId)",
                    "pendingSubscriptionAdds_\(localProfileId)", "pendingSubscriptionRemovals_\(localProfileId)",
                    "groupsStateOwner_\(profileName)"] {
            defaults.removeObject(forKey: key)
        }
    }

    private func baseKey(profileName: String, localProfileId: String) -> String {
        "groupAssignmentsBase_\(localProfileId)_\(profileName)"
    }

    private func flagKey(localProfileId: String) -> String { "groupAssignmentsDeliberatelyEmptied_\(localProfileId)" }

    private var savedBase: [String: String]? {
        guard let data = UserDefaults.standard.data(forKey: baseKey(profileName: profileName, localProfileId: localProfileId)) else {
            return nil
        }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    private var flagIsSet: Bool { UserDefaults.standard.object(forKey: flagKey(localProfileId: localProfileId)) != nil }

    private func rows(_ pairs: [(String, String)]) -> [ProGroupAssignment] {
        pairs.map { ProGroupAssignment(podcastUrl: $0.0, groupId: $0.1) }
    }

    /// A spy whose server holds `server` at `version`.
    private func spy(server: [(String, String)] = [], version: Int64? = 7) -> SpyGroupsProClient {
        let spy = SpyGroupsProClient()
        spy.assignmentsToReturn = rows(server)
        spy.assignmentsVersionToReturn = version
        return spy
    }

    private func sync(_ client: SpyGroupsProClient) async {
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: client)
    }

    // MARK: - Order and version

    func test_assignments_pullHappensBeforeThePush_andAfterTheGroupsPull() async {
        podcastA.groupId = "S1"
        let client = spy()

        await sync(client)

        XCTAssertEqual(Array(client.callOrder.suffix(3)), ["getGroups", "getGroupAssignments", "syncGroupAssignments"])
    }

    func test_assignments_pushCarriesThePulledVersion() async {
        podcastA.groupId = "S1"
        let client = spy(version: 7)

        await sync(client)

        XCTAssertEqual(client.pushedAssignmentBaseVersions, [7])
    }

    // MARK: - Merge outcomes through the flow

    /// Review Focus 4: the first 26.10.1 sync for a user whose folders exist only on the iPhone.
    func test_assignments_firstSync_withAnEmptyServer_pushesEveryLocalMembership() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let client = spy(server: [], version: 0)

        await sync(client)

        XCTAssertEqual(client.pushedAssignments, [rows([(urlA, "S1"), (urlB, "S2")])])
        XCTAssertEqual(client.pushedAssignmentBaseVersions, [0])
        XCTAssertEqual([podcastA.groupId, podcastB.groupId], ["S1", "S2"], "nothing is lost locally")
        XCTAssertEqual(savedBase, [urlA: "S1", urlB: "S2"], "the settled set is the next sync's base")
    }

    func test_assignments_firstMerge_collisionTakesTheServerGroup() async {
        podcastA.groupId = "S1"
        let client = spy(server: [(urlA, "S2")])

        await sync(client)

        XCTAssertEqual(podcastA.groupId, "S2", "the web's group wins a first-merge collision")
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "the merge equals the server, so nothing is pushed")
    }

    func test_assignments_noPush_whenTheMergeEqualsTheServer() async {
        podcastA.groupId = "S1"
        let client = spy(server: [(urlA, "S1")])

        await sync(client)

        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"))
        XCTAssertEqual(savedBase, [urlA: "S1"], "the settled set is the base even when nothing was pushed")
    }

    private struct GenreFeed: FeedFetching {
        var category = "One"

        func fetchFeed(url feedUrl: String, authHeader: String?) async throws
            -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
            (ParsedPodcast(title: "Show", categories: [category]), [])
        }
    }

    private func addStarterSubscription(_ url: String) async throws -> Podcast {
        manager = PodcastManager(modelContext: context, feedFetcher: GenreFeed())
        try await manager.addSubscription(url: url)
        let show = try XCTUnwrap(manager.subscriptions.first { $0.url == url })
        XCTAssertEqual(show.groupId, "S1", "the ordinary local genre folder the starter uses")
        return show
    }

    func test_existingRemoteFolderBeatsAnAutomaticStarterAfterRelaunch() async throws {
        let url = "https://remote-folder.example.com/feed.xml"
        await sync(spy(server: [(url, "S2")]))
        XCTAssertEqual(savedBase, [:], "the settled base only includes subscriptions this device held")

        _ = try await addStarterSubscription(url)
        // A fresh manager and context must make the same decision after app relaunch.
        manager = PodcastManager(modelContext: ModelContext(container))
        let client = spy(server: [(url, "S2")])
        await sync(client)

        XCTAssertEqual(manager.subscriptions.first { $0.url == url }?.groupId, "S2")
        XCTAssertTrue(client.pushedAssignments.isEmpty)
        XCTAssertEqual(savedBase, [url: "S2"])
    }

    func test_remoteFolderInAConflictBodyBeatsTheStarterAnEarlierPullHadNotSeen() async throws {
        let url = "https://remote-conflict.example.com/feed.xml"
        await sync(spy())
        let show = try await addStarterSubscription(url)
        let client = spy()
        client.assignmentOutcomes = [.versionConflict(assignmentsVersion: 9, serverAssignments: rows([(url, "S2")]))]

        await sync(client)

        XCTAssertEqual(show.groupId, "S2")
        XCTAssertEqual(client.pushedAssignments, [rows([(url, "S1")])], "the retry now agrees with the remote")
        XCTAssertEqual(savedBase, [url: "S2"])
    }

    func test_reaffirmingTheStarterFolderOrOrganizingByGenreIsAnIntentionalMove() async throws {
        await sync(spy())
        let reaffirmedURL = "https://manual-starter.example.com/feed.xml"
        let organizedURL = "https://organized-starter.example.com/feed.xml"
        let reaffirmed = try await addStarterSubscription(reaffirmedURL)
        let organized = try await addStarterSubscription(organizedURL)
        manager.setGroupFromUser("S1", for: [reaffirmed])
        manager.setGroupFromUser(nil, for: [organized])
        XCTAssertNil(organized.groupId)
        XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: localProfileId), 1)

        let client = spy(server: [(reaffirmedURL, "S2"), (organizedURL, "S2")])
        await sync(client)

        XCTAssertEqual(reaffirmed.groupId, "S1")
        XCTAssertEqual(organized.groupId, "S1")
        XCTAssertEqual(client.pushedAssignments, [rows([(reaffirmedURL, "S1"), (organizedURL, "S1")])])
    }

    func test_existingRemoteFolderBeatsTheAutomaticGenreOfAFolderlessImport() async throws {
        let url = "https://import-starter.example.com/feed.xml"
        await sync(spy())
        let payload = NewPodcastPayload(url: url, parsed: .init(title: "Imported", categories: ["One"]),
                                        episodes: [], sortOrder: 2)
        let imported = await manager.addImportedPodcast(payload, credentials: nil, settings: nil, groupName: nil)
        XCTAssertTrue(imported)
        let show = try XCTUnwrap(manager.subscriptions.first { $0.url == url })
        XCTAssertEqual(show.groupId, "S1")

        let client = spy(server: [(url, "S2")])
        await sync(client)

        XCTAssertEqual(show.groupId, "S2")
        XCTAssertTrue(client.pushedAssignments.isEmpty)
    }

    func test_reaffirmingTheAdoptedFolderWhileAPushAwaitsSurvivesAConflict() async throws {
        let url = "https://remote-reaffirmed.example.com/feed.xml"
        let groups = PodcastGroup.loadGroups(forProfileId: localProfileId)
        PodcastGroup.saveGroups(groups + [.init(id: "S3", name: "Three", sortOrder: 2)], forProfileId: localProfileId)
        await sync(spy())
        let show = try await addStarterSubscription(url)
        manager.setGroupFromUser("S1", for: [podcastB])
        let client = spy(server: [(url, "S2")])
        client.assignmentOutcomes = [.versionConflict(assignmentsVersion: 9, serverAssignments: rows([(url, "S3")]))]
        client.duringAssignmentPush = { [self] in
            guard let current = manager.subscriptions.first(where: { $0.url == url }), current.groupId == "S2" else { return }
            manager.setGroupFromUser("S2", for: [current])
        }

        await sync(client)

        XCTAssertEqual(show.groupId, "S2")
        let expected = rows([(urlB, "S1"), (url, "S2")])
        XCTAssertEqual(client.pushedAssignments, [expected, expected])
    }

    func test_ungroupingTheLastStarterDuringAPushKeepsTheNewEmptyIntent() async throws {
        let url = "https://ungrouped-starter.example.com/feed.xml"
        await sync(spy())
        let show = try await addStarterSubscription(url)
        let assigning = spy()
        assigning.duringAssignmentPush = { [self] in
            guard let current = manager.subscriptions.first(where: { $0.url == url }) else { return }
            manager.setGroupFromUser(nil, for: [current])
        }

        await sync(assigning)
        XCTAssertNil(show.groupId)
        XCTAssertEqual(savedBase, [url: "S1"], "the in-flight push accepted the previous assignment")
        XCTAssertTrue(flagIsSet, "the listener's later ungroup is still owed")
        let ungrouping = spy(server: [(url, "S1")], version: 8)
        await sync(ungrouping)

        XCTAssertEqual(ungrouping.pushedAssignments, [[]])
        XCTAssertEqual(ungrouping.pushedAssignmentAllowEmpty, [true])
        XCTAssertFalse(flagIsSet)
    }

    func test_starterCreatedDuringTheAssignmentsPullWaitsForTheFolderToSync() async throws {
        let url = "https://new-starter.example.com/feed.xml"
        await sync(spy())
        manager = PodcastManager(modelContext: context, feedFetcher: GenreFeed(category: "New Genre"))
        let first = spy()
        first.duringAssignmentPull = { [self] in try await manager.addSubscription(url: url) }

        await sync(first)
        let show = try XCTUnwrap(manager.subscriptions.first { $0.url == url })
        let starter = try XCTUnwrap(PodcastGroup.loadGroups(forProfileId: localProfileId).first { $0.name == "New Genre" })
        XCTAssertEqual(show.groupId, starter.id)
        XCTAssertTrue(first.pushedAssignments.isEmpty, "the folder wasn't part of the confirmed groups for this cycle")

        await sync(spy(server: [(url, "S2")], version: 8))

        XCTAssertEqual(show.groupId, "S2", "clearing the starter before it was considered would lose remote priority")
    }

    // MARK: - Gates

    func test_assignments_pullFailure_neverPushes() async {
        struct PullFailed: Error {}
        let rows: [(name: String, configure: (SpyGroupsProClient) -> Void)] = [
            ("the pull throws", { $0.getGroupAssignmentsError = PullFailed() }),
            ("the pull answers nothing", { $0.assignmentsToReturn = nil }),
            ("the pull has no assignmentsVersion", { $0.assignmentsVersionToReturn = nil }),
        ]
        for row in rows {
            podcastA.groupId = "S1"
            let client = spy(server: [])
            row.configure(client)

            await sync(client)

            XCTAssertTrue(client.callOrder.contains("getGroupAssignments"), row.name)
            XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "\(row.name): a push needs a pulled version")
            XCTAssertNil(savedBase, "\(row.name): nothing was settled")
        }
    }

    func test_assignments_skipped_whenTheGroupsPushFailed() async {
        struct PushFailed: Error {}
        podcastA.groupId = "S1"
        let client = spy()
        client.syncGroupsError = PushFailed()

        await sync(client)

        XCTAssertFalse(client.callOrder.contains("getGroupAssignments"))
    }

    func test_assignments_skipped_whenTheGroupsPullFailed() async {
        struct PullFailed: Error {}
        podcastA.groupId = "S1"
        let client = spy()
        client.getGroupsError = PullFailed()

        await sync(client)

        XCTAssertFalse(client.callOrder.contains("getGroupAssignments"))
    }

    // MARK: - allowEmpty

    func test_assignments_deliberateEmptyFlag_isCleared_whenTheServerAlreadyHoldsNothing() async {
        UserDefaults.standard.set(true, forKey: flagKey(localProfileId: localProfileId))
        let client = spy(server: [])

        await sync(client)

        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "nothing to replace")
        XCTAssertNil(UserDefaults.standard.object(forKey: flagKey(localProfileId: localProfileId)))
        XCTAssertEqual(savedBase, [:])
    }

    func test_assignments_routinePush_neverSendsAllowEmpty() async {
        podcastA.groupId = "S1"
        let client = spy()

        await sync(client)

        XCTAssertEqual(client.pushedAssignmentAllowEmpty, [false])
    }

    func test_assignments_ungroupingTheLastPodcastFromUser_sendsAllowEmptyOnce_andClearsIt() async {
        podcastA.groupId = "S1"
        let client = spy(server: [])
        await sync(client)
        XCTAssertEqual(client.pushedAssignmentAllowEmpty, [false], "precondition: the first sync pushed the membership")

        // The person ungroups the only grouped show; the server still holds its row.
        manager.setGroupFromUser(nil, for: [podcastA])
        XCTAssertTrue(flagIsSet, "ungrouping the last grouped show records the intent")
        client.assignmentsToReturn = rows([(urlA, "S1")])
        client.assignmentsVersionToReturn = 8
        await sync(client)

        XCTAssertEqual(client.pushedAssignments.last, [])
        XCTAssertEqual(client.pushedAssignmentAllowEmpty, [false, true], "the empty replace carries the person's intent")
        XCTAssertFalse(flagIsSet, "and the flag is spent")
        XCTAssertNil(podcastA.groupId)

        // The server now holds nothing; the next sync has nothing to replace and never asserts the flag again.
        client.assignmentsToReturn = []
        client.assignmentsVersionToReturn = 9
        await sync(client)
        XCTAssertEqual(client.pushedAssignmentAllowEmpty, [false, true])
    }

    /// The flag describes an empty set: a push with rows in it is not the person's emptying, whatever is left of the flag.
    func test_assignments_staleDeliberateEmptyFlag_isDropped_whenTheSetToPushIsNotEmpty() async {
        podcastA.groupId = "S1"
        UserDefaults.standard.set(true, forKey: flagKey(localProfileId: localProfileId))
        let client = spy(server: [])

        await sync(client)

        XCTAssertEqual(client.pushedAssignmentAllowEmpty, [false])
        XCTAssertFalse(flagIsSet)
    }

    /// An empty set that no person asked for (here the show lost its group without `setGroupFromUser`) is not sent: the
    /// server would refuse it, and the guard is the client's own.
    func test_assignments_anEmptySet_withoutThePersonsIntent_isNotSent() async {
        podcastA.groupId = "S1"
        let client = spy(server: [])
        await sync(client)
        XCTAssertEqual(savedBase, [urlA: "S1"], "precondition: a settled base names A")

        podcastA.groupId = nil
        client.callOrder = []
        client.assignmentsToReturn = rows([(urlA, "S1")])
        client.assignmentsVersionToReturn = 8
        await sync(client)

        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "an empty replace needs the person's intent")
        XCTAssertEqual(savedBase, [urlA: "S1"], "and the base is not advanced past what the server holds")
    }

    func test_setGroupFromUser_recordsTheIntent_onlyWhenTheLastGroupedShowIsUngrouped() {
        let rows: [(name: String, grouped: [String?], ungroup: [Int], expectFlag: Bool)] = [
            ("the only grouped show is ungrouped", ["S1", nil], [0], true),
            ("one of two grouped shows is ungrouped", ["S1", "S2"], [0], false),
            ("both grouped shows are ungrouped together", ["S1", "S2"], [0, 1], true),
            ("an ungrouped show is ungrouped again", [nil, nil], [0], false),
            // Carry 15: a folder this profile does not hold is another profile's, and is not a grouped show of this one.
            ("the other grouped show sits in a folder this profile does not hold", ["S1", "another-profiles-folder"], [0], true),
            ("a show under a folder this profile does not hold is ungrouped", ["another-profiles-folder", nil], [0], false),
        ]
        for row in rows {
            UserDefaults.standard.removeObject(forKey: flagKey(localProfileId: localProfileId))
            podcastA.groupId = row.grouped[0]
            podcastB.groupId = row.grouped[1]

            manager.setGroupFromUser(nil, for: row.ungroup.map { [podcastA!, podcastB!][$0] })

            XCTAssertEqual(flagIsSet, row.expectFlag, row.name)
            XCTAssertTrue(row.ungroup.allSatisfy { [podcastA!, podcastB!][$0].groupId == nil }, row.name)
        }

        UserDefaults.standard.removeObject(forKey: flagKey(localProfileId: localProfileId))
        podcastA.groupId = nil
        podcastB.groupId = nil
        manager.setGroupFromUser("S2", for: [podcastA])
        XCTAssertEqual(podcastA.groupId, "S2")
        XCTAssertFalse(flagIsSet, "putting a show in a group never records an emptying")
    }

    // MARK: - Conflicts and refusals

    func test_assignments_versionConflict_reMergesFromTheBody_andRetriesOnceWithItsVersion() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let web = "https://web-only.example.com/feed.xml"
        let client = spy(server: [], version: 7)
        client.assignmentOutcomes = [
            .versionConflict(assignmentsVersion: 9, serverAssignments: rows([(urlB, "S1"), (web, "S2")])),
            .success(assignmentsVersion: 10),
        ]

        await sync(client)

        XCTAssertEqual(client.pushedAssignmentBaseVersions, [7, 9], "the retry carries the conflict body's version")
        XCTAssertEqual(client.pushedAssignments.first, rows([(urlA, "S1"), (urlB, "S2")]))
        XCTAssertEqual(client.pushedAssignments.last, rows([(urlA, "S1"), (urlB, "S1"), (web, "S2")]),
                       "the retry is the merge of the body, not of the first pull")
        XCTAssertEqual(podcastB.groupId, "S1", "the body's group wins a first-merge collision here too")
        XCTAssertEqual(savedBase, [urlA: "S1", urlB: "S1"], "the base holds this profile's shows, not the web's other rows")
    }

    /// The re-merge starts from what this device held before the first merge: a group the first merge adopted from the pull is
    /// the server's value, not an edit made here, and the conflict body may have moved the show back.
    func test_assignments_versionConflict_revertsWhatTheFirstMergeAdopted() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let client = spy(server: [(urlA, "S2")], version: 7)
        client.assignmentOutcomes = [
            .versionConflict(assignmentsVersion: 9, serverAssignments: rows([(urlA, "S1")])),
            .success(assignmentsVersion: 10),
        ]

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.first, rows([(urlA, "S2"), (urlB, "S2")]), "the first merge adopted the pull's group for A")
        XCTAssertEqual(client.pushedAssignments.last, rows([(urlA, "S1"), (urlB, "S2")]), "the body's group wins instead")
        XCTAssertEqual(podcastA.groupId, "S1", "and A follows it locally, not the pull's")
        XCTAssertEqual(savedBase, [urlA: "S1", urlB: "S2"])
    }

    func test_assignments_versionConflict_whoseReMergeEqualsTheBody_pushesNothingMore() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let client = spy(server: [], version: 7)
        client.assignmentOutcomes = [.versionConflict(assignmentsVersion: 9, serverAssignments: rows([(urlA, "S1"), (urlB, "S2")]))]

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.count, 1, "the other writer already put the server where this device wants it")
        XCTAssertEqual(savedBase, [urlA: "S1", urlB: "S2"])
    }

    func test_assignments_secondConflict_stopsUntilTheNextSync() async {
        podcastA.groupId = "S1"
        let client = spy(server: [], version: 7)
        let body = rows([(urlB, "S2")])
        client.assignmentOutcomes = [
            .versionConflict(assignmentsVersion: 9, serverAssignments: body),
            .versionConflict(assignmentsVersion: 11, serverAssignments: body),
        ]

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.count, 2, "one retry, then stop")
        XCTAssertNil(savedBase, "an unconfirmed push is not a base")
    }

    func test_assignments_emptyReplaceRefused_isNotRetried() async {
        podcastA.groupId = "S1"
        let client = spy(server: [], version: 7)
        client.assignmentOutcomes = [.emptyReplaceRefused(assignmentsVersion: 7, count: 2)]

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.count, 1)
        XCTAssertNil(savedBase)
    }

    func test_assignments_bodyTooLarge_isNotRetried_andTheBaseIsNotSaved() async {
        podcastA.groupId = "S1"
        let client = spy(server: [], version: 7)
        client.assignmentOutcomes = [.notSentBodyTooLarge(bytes: 2_000_000)]

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.count, 1)
        XCTAssertNil(savedBase)
    }

    /// Carry 16. A conflict body that moved a show the first merge left alone is adopted locally by the re-merge, and the base
    /// must say so before the sync settles: a second push that conflicts again leaves the base as it stands, and a base still
    /// naming the old group would read the adoption as an edit made here on the next sync and push it back over the web's.
    func test_assignments_reMergeAdoption_isRecordedInTheBase_evenWhenTheSecondPushDoesNotLand() async {
        podcastA.groupId = "S1"
        let client = spy(server: [], version: 3)
        await sync(client)
        XCTAssertEqual(savedBase, [urlA: "S1"], "precondition: the first sync settled a base naming A in S1")

        // The person files B in S2, the server still holds only A; the push conflicts because the web moved A to S2.
        manager.setGroupFromUser("S2", for: [podcastB])
        client.assignmentsToReturn = rows([(urlA, "S1")])
        client.assignmentsVersionToReturn = 8
        client.assignmentOutcomes = [
            .versionConflict(assignmentsVersion: 9, serverAssignments: rows([(urlA, "S2")])),
            .versionConflict(assignmentsVersion: 11, serverAssignments: rows([(urlA, "S2")])),
        ]
        await sync(client)

        XCTAssertEqual(podcastA.groupId, "S2", "precondition: the re-merge adopted the web's group for A")
        XCTAssertEqual(savedBase?[urlA], "S2", "and the base records the adoption, though the second push never landed")
    }

    // MARK: - A folder a person deletes takes its server rows with it (carry 52)

    /// The deleting side of `ManageGroupsView.deleteGroups`: ungroup the shows through `setGroupFromUser`, record the deletion,
    /// then drop the folder from the stored list.
    private func deleteFolder(_ id: String, shows: [Podcast]) {
        manager.setGroupFromUser(nil, for: shows)
        manager.recordGroupsDeletedByUser([id], profileId: localProfileId)
        PodcastGroup.saveGroups(PodcastGroup.loadGroups(forProfileId: localProfileId).filter { $0.id != id }, forProfileId: localProfileId)
    }

    /// A YourPods Pro profile active, as the app has it: only a Pro profile pushes assignments.
    private func useProProfile() throws {
        let suite = "GroupAssignmentsSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let profile = ServerProfile(id: localProfileId, name: "Pro", baseUrl: "https://api.yourpods.app", username: "u",
                                    deviceId: "d", profileType: .yourpodsPro, proProfileName: profileName)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(localProfileId, forKey: "activeProfileId")
        manager.settingsManager = SettingsManager.withTestAccounts(defaults: defaults)
        extraDefaultsKeys.append(deletedFoldersKey(localProfileId: localProfileId))
    }

    private func deletedFoldersKey(localProfileId: String) -> String { "groupAssignmentsDeletedGroups_\(localProfileId)" }

    /// The server still holds the rows that name the deleted folder: nothing the merge sees as a difference, since a row for
    /// a folder this device no longer holds is outside what it reads. The person's deletion is what sends them away.
    func test_assignments_aFolderTheUserDeleted_isPushedWithoutItsRows_andAllowEmptyOnlyWhenThatEmptiesTheSet() async throws {
        try useProProfile()
        let urlC = "https://c.example.com/feed.xml"
        let podcastC = try subscribe(urlC)
        podcastA.groupId = "S1"
        podcastB.groupId = "S1"
        podcastC.groupId = "S2"
        let client = spy(server: [], version: 3)
        await sync(client)
        XCTAssertEqual(client.pushedAssignments.last, rows([(urlA, "S1"), (urlB, "S1"), (urlC, "S2")]), "precondition: the first sync settled all three")

        // Row 1: S1 holds two shows and S2 stays.
        deleteFolder("S1", shows: [podcastA, podcastB])
        client.assignmentsToReturn = rows([(urlA, "S1"), (urlB, "S1"), (urlC, "S2")])
        client.assignmentsVersionToReturn = 8
        await sync(client)

        XCTAssertEqual(client.pushedAssignments.last, rows([(urlC, "S2")]), "the push lacks the deleted folder's two rows")
        XCTAssertEqual(client.pushedAssignmentBaseVersions.last, 8, "and carries the version it just pulled")
        XCTAssertEqual(client.pushedAssignmentAllowEmpty.last, false, "the set is not empty: no allowEmpty")
        XCTAssertNil(UserDefaults.standard.object(forKey: deletedFoldersKey(localProfileId: localProfileId)), "the record is spent once the server holds the result")

        // Row 2: S2 is the last folder; deleting it empties the set. The shows are no longer on this device, so the person's
        // ungrouping flag is not what carries the intent: the deletion is.
        let pushesBefore = client.pushedAssignments.count
        manager.recordGroupsDeletedByUser(["S2"], profileId: localProfileId)
        PodcastGroup.saveGroups([], forProfileId: localProfileId)
        UserDefaults.standard.removeObject(forKey: flagKey(localProfileId: localProfileId))
        podcastC.groupId = nil
        client.assignmentsToReturn = rows([(urlC, "S2")])
        client.assignmentsVersionToReturn = 9
        await sync(client)

        XCTAssertEqual(client.pushedAssignments.count, pushesBefore + 1)
        XCTAssertEqual(client.pushedAssignments.last, [], "the last folder's rows are gone from the push")
        XCTAssertEqual(client.pushedAssignmentAllowEmpty.last, true, "and only here, where the deletion empties the set, is allowEmpty sent")
        XCTAssertEqual(client.pushedAssignmentAllowEmpty.dropLast().filter { $0 }.count, 0, "no earlier push claimed it")
    }

    /// The server's second condition for the deferred push: when this cycle's groups push conflicts and the re-merge keeps a folder
    /// this device deleted (another device edited it), that folder's assignments survive and the shows are filed in it again here.
    /// `deleteGroups` had ungrouped them locally, and the merge read that as an edit made here and removed their rows.
    private func settleThreeShows() async throws -> (client: SpyGroupsProClient, podcastC: Podcast) {
        try useProProfile()
        let podcastC = try subscribe("https://c.example.com/feed.xml")
        podcastA.groupId = "S1"
        podcastB.groupId = "S1"
        podcastC.groupId = "S2"
        let client = spy(server: [], version: 3)
        await sync(client)
        XCTAssertEqual(client.pushedAssignments.last?.count, 3, "precondition: the first sync settled all three")
        return (client, podcastC)
    }

    private func keptByConflict(_ ids: [String]) -> GroupsSyncOutcome {
        .versionConflict(groupsVersion: 9, serverGroups: ids.enumerated().map { ProGroup(id: $0.element, name: $0.element, sortOrder: $0.offset, iconName: nil, colorHex: nil) })
    }

    /// Deletes S1 (two shows), then syncs with a groups push that conflicts, the body keeping S1 and S2, and the assignments pull
    /// answering `serverRows` (A, B, C stand for the three shows).
    private func syncAfterDeletingS1WithAKeepingConflict(serverRows: [(String, String)]) async throws -> SpyGroupsProClient {
        let (client, _) = try await settleThreeShows()
        let urls = ["A": urlA, "B": urlB, "C": "https://c.example.com/feed.xml"]
        deleteFolder("S1", shows: [podcastA, podcastB])
        XCTAssertNil(podcastA.groupId, "precondition: the deletion ungrouped the shows here")
        client.outcomeToReturn = keptByConflict(["S1", "S2"])
        client.assignmentsToReturn = rows(serverRows.map { (urls[$0.0]!, $0.1) })
        client.assignmentsVersionToReturn = 8
        await sync(client)
        return client
    }

    private func assertKeptFolderSurvived(_ client: SpyGroupsProClient, groups expected: [String?],
                                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual([podcastA.groupId, podcastB.groupId], expected,
                       "the shows are filed in the kept folder again, or where the other device put them", file: file, line: line)
        XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: localProfileId).map(\.id).sorted(), ["S1", "S2"], "the folder is held again",
                       file: file, line: line)
        XCTAssertEqual(client.pushedAssignments.count, 1, "no push removes the kept folder's rows (the first sync's push is the only one)",
                       file: file, line: line)
        XCTAssertNil(UserDefaults.standard.object(forKey: deletedFoldersKey(localProfileId: localProfileId)), "the record is spent",
                     file: file, line: line)
        XCTAssertEqual(client.pushedAssignmentAllowEmpty.filter { $0 }, [], "never allowEmpty", file: file, line: line)
    }

    func test_assignments_aFolderTheGroupsConflictKept_keepsItsRows_refilesTheShows_andSpendsTheRecord() async throws {
        let client = try await syncAfterDeletingS1WithAKeepingConflict(serverRows: [("A", "S1"), ("B", "S1"), ("C", "S2")])

        assertKeptFolderSurvived(client, groups: ["S1", "S1"])
    }

    /// Another device also moved a show: the server's value for a re-filed show wins, as it does for any show nobody edited here.
    func test_assignments_aFolderTheGroupsConflictKept_takesTheServersValueForAMovedShow() async throws {
        let client = try await syncAfterDeletingS1WithAKeepingConflict(serverRows: [("A", "S2"), ("B", "S1"), ("C", "S2")])

        assertKeptFolderSurvived(client, groups: ["S2", "S1"])
    }

    /// The record entry for a folder the conflict brought back is cleared where it is learned, not only by a settled push: here the
    /// assignments pull fails, so nothing settles.
    func test_assignments_aFolderTheConflictKept_clearsItsRecordEntry_evenWhenNothingSettles() async throws {
        let (client, _) = try await settleThreeShows()
        deleteFolder("S1", shows: [podcastA, podcastB])
        client.outcomeToReturn = keptByConflict(["S1", "S2"])
        struct PullFailed: Error {}
        client.getGroupAssignmentsError = PullFailed()

        await sync(client)

        XCTAssertNil(UserDefaults.standard.object(forKey: deletedFoldersKey(localProfileId: localProfileId)), "the kept folder's entry is gone")
    }

    /// The other side: the conflict body no longer lists the folder, so it really is gone and the rows go, as before.
    func test_assignments_aFolderTheConflictDoesNotKeep_stillLosesItsRows() async throws {
        let (client, _) = try await settleThreeShows()
        let urlC = "https://c.example.com/feed.xml"
        deleteFolder("S1", shows: [podcastA, podcastB])
        client.outcomeToReturn = keptByConflict(["S2"])
        client.assignmentsToReturn = rows([(urlA, "S1"), (urlB, "S1"), (urlC, "S2")])
        client.assignmentsVersionToReturn = 8

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.last, rows([(urlC, "S2")]), "the gone folder's rows are dropped")
        XCTAssertNil(podcastA.groupId)
    }

    /// `allowEmpty` follows the deletion only when every row the push removes is on a folder a person deleted here. A row on
    /// some other folder this profile does not hold, which nobody deleted here, is not wiped by it.
    func test_assignments_allowEmpty_neverWipesARowOnAnUnheldFolderNobodyDeletedHere() async throws {
        try useProProfile()
        podcastA.groupId = "S1"
        let client = spy(server: [], version: 3)
        await sync(client)
        XCTAssertEqual(savedBase, [urlA: "S1"], "precondition: settled")
        manager.recordGroupsDeletedByUser(["S1"], profileId: localProfileId)
        PodcastGroup.saveGroups([], forProfileId: localProfileId)
        podcastA.groupId = nil
        UserDefaults.standard.removeObject(forKey: flagKey(localProfileId: localProfileId))
        client.assignmentsToReturn = rows([(urlA, "S1"), ("https://web-only.example.com/feed.xml", "web-folder")])
        client.assignmentsVersionToReturn = 8
        let pushesBefore = client.pushedAssignments.count

        await sync(client)

        XCTAssertEqual(client.pushedAssignmentAllowEmpty.filter { $0 }, [], "no allowEmpty: true while a row sits on a folder nobody deleted here")
        XCTAssertEqual(client.pushedAssignments.count, pushesBefore, "and nothing empty is sent over the web's row")
    }

    /// An orphan row the server holds with no person's deletion behind it is the server's to keep:
    /// without the record there is no push, as before.
    func test_assignments_aRowForAFolderNobodyDeletedHere_isNotPushedAway() async throws {
        try useProProfile()
        podcastA.groupId = "S1"
        let client = spy(server: [(urlA, "S1"), ("https://web-only.example.com/feed.xml", "web-folder")], version: 5)

        await sync(client)

        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "no deletion was recorded: nothing to push")
    }

    /// The record is only taken on a YourPods Pro profile: nothing else pushes assignments, so nothing else should keep a
    /// record nothing would ever spend.
    func test_recordGroupsDeletedByUser_isNotTakenOutsideAProProfile() throws {
        let rows: [(name: String, profileType: ProfileType?)] = [("gPodder", .gpodder), ("gpodder.net", .gpodderNet), ("Vault, no profile", nil)]
        for row in rows {
            let suite = "GroupAssignmentsSyncTests.nonpro.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            if let type = row.profileType {
                let profile = ServerProfile(id: localProfileId, name: row.name, baseUrl: "https://x.example.com", username: "u",
                                            deviceId: "d", profileType: type)
                defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
                defaults.set(localProfileId, forKey: "activeProfileId")
            }
            manager.settingsManager = SettingsManager.withTestAccounts(defaults: defaults)

            manager.recordGroupsDeletedByUser(["S1"], profileId: localProfileId)

            XCTAssertNil(UserDefaults.standard.object(forKey: deletedFoldersKey(localProfileId: localProfileId)), row.name)
        }
    }

    // MARK: - Damaged or foreign group lists

    /// The groups step refuses to read a corrupt blob as "no groups" (`loadGroupsChecked`), and so does this one: with `known`
    /// empty the merge would otherwise treat every show's group as dangling.
    func test_assignments_aCorruptGroupList_isDamage_notNoGroups() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        UserDefaults.standard.set(Data([0xDE, 0xAD, 0xBE, 0xEF]), forKey: "podcastGroups_\(localProfileId)")
        XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: localProfileId), .corrupt, "precondition")
        let client = spy(server: [(urlA, "S2")])

        await sync(client)

        XCTAssertEqual([podcastA.groupId, podcastB.groupId], ["S1", "S2"], "no show loses its group to damaged storage")
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"))
        XCTAssertNil(savedBase, "nothing was settled")
    }

    /// `Podcast.groupId` is one field shared by every profile, while groups are per profile: an id this profile does not hold
    /// may be another profile's folder. Its sync leaves it alone and never names it in a push.
    func test_assignments_anotherProfilesFolder_isLeftAlone_andNeverPushed() async {
        let foreign = "folder-of-another-profile"
        podcastA.groupId = foreign
        podcastB.groupId = "S2"
        let client = spy(server: [], version: 4)

        await sync(client)

        XCTAssertEqual(podcastA.groupId, foreign, "the other profile's folder is still on the show")
        XCTAssertEqual(client.pushedAssignments, [rows([(urlB, "S2")])], "and no push names it")
    }

    /// A profile with no groups at all (`.notFound`) is the extreme case: every local id is dangling.
    func test_assignments_aProfileWithNoGroups_leavesEveryShowsGroupAlone() async {
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(localProfileId)")
        XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: localProfileId), .notFound, "precondition")
        podcastA.groupId = "folder-of-another-profile"
        podcastB.groupId = "S2"
        let client = spy(server: [(urlA, "S1")], version: 4)

        await sync(client)

        XCTAssertEqual([podcastA.groupId, podcastB.groupId], ["folder-of-another-profile", "S2"])
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "nothing this profile holds differs from the server")
    }

    // MARK: - An unsettled sync still records what it adopted

    /// A merge that adopted the server's group for a show wrote it to the show. If the sync then fails to settle, the base must
    /// not still name the old group: the next merge would read the adoption as an edit made here. Only when a base exists: a
    /// first merge leaves none, so "missing" can never mean "ungrouped" for the shows it did not touch.
    func test_assignments_anUnsettledSync_recordsWhatItAdopted_whenABaseExists() async {
        struct PushFailed: Error {}
        let rows: [(name: String, configure: (SpyGroupsProClient) -> Void)] = [
            ("the push throws", { $0.syncGroupAssignmentsError = PushFailed() }),
            ("the server refuses an empty replace", { $0.assignmentOutcomes = [.emptyReplaceRefused(assignmentsVersion: 8, count: 1)] }),
            ("the body is over the cap", { $0.assignmentOutcomes = [.notSentBodyTooLarge(bytes: 2_000_000)] }),
            ("the push conflicts twice", {
                let body = [ProGroupAssignment(podcastUrl: "https://a.example.com/feed.xml", groupId: "S2")]
                $0.assignmentOutcomes = [.versionConflict(assignmentsVersion: 9, serverAssignments: body),
                                         .versionConflict(assignmentsVersion: 11, serverAssignments: body)]
            }),
        ]
        for row in rows {
            UserDefaults.standard.removeObject(forKey: baseKey(profileName: profileName, localProfileId: localProfileId))
            podcastA.groupId = "S1"
            podcastB.groupId = nil
            await sync(spy(server: [], version: 7))
            XCTAssertEqual(savedBase, [urlA: "S1"], "\(row.name): precondition: a settled base")

            // The web moves A to S2; the person groups B, so a push is due.
            podcastB.groupId = "S1"
            let client = spy(server: [(urlA, "S2")], version: 8)
            row.configure(client)
            await sync(client)

            XCTAssertEqual(podcastA.groupId, "S2", "\(row.name): A adopted the web's group")
            XCTAssertEqual(savedBase, [urlA: "S2"], "\(row.name): the base names the adopted group, and leaves B (an unsettled edit) out")
        }
    }

    func test_assignments_afterAnUnsettledSync_aLaterServerMove_isNotRevertedByTheAdoption() async {
        struct PushFailed: Error {}
        PodcastGroup.saveGroups([PodcastGroup(id: "S1", name: "One", sortOrder: 0), PodcastGroup(id: "S2", name: "Two", sortOrder: 1),
                                 PodcastGroup(id: "S3", name: "Three", sortOrder: 2)], forProfileId: localProfileId)
        podcastA.groupId = "S1"
        await sync(spy(server: [], version: 7))
        podcastB.groupId = "S1"
        let failing = spy(server: [(urlA, "S2")], version: 8)
        failing.syncGroupAssignmentsError = PushFailed()
        await sync(failing)
        XCTAssertEqual(podcastA.groupId, "S2", "precondition: A adopted S2 and the push failed")

        // The web moves A again before the next successful sync.
        let next = spy(server: [(urlA, "S3")], version: 9)
        await sync(next)

        XCTAssertEqual(podcastA.groupId, "S3", "the later move is adopted, not overwritten by the earlier adoption")
        XCTAssertEqual(next.pushedAssignments, [rows([(urlA, "S3"), (urlB, "S1")])], "and S2 is never pushed")
    }

    func test_assignments_aFailedFirstPush_leavesTheBaseNil() async {
        struct PushFailed: Error {}
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let client = spy(server: [(urlA, "S2")], version: 7)
        client.syncGroupAssignmentsError = PushFailed()

        await sync(client)

        XCTAssertEqual(podcastA.groupId, "S2", "precondition: the merge adopted S2 for A")
        XCTAssertNil(savedBase, "a partial base would turn the first-merge rule into \"missing means ungrouped\"")
    }

    func test_assignments_aCorruptSavedBase_isReadAsAFirstMerge() async {
        UserDefaults.standard.set(Data("not json".utf8), forKey: baseKey(profileName: profileName, localProfileId: localProfileId))
        podcastA.groupId = "S1"
        let client = spy(server: [(urlA, "S2")])

        await sync(client)

        XCTAssertEqual(podcastA.groupId, "S2", "first-merge rule: the web's group wins a collision")
    }

    // MARK: - Local state is read again after a push

    /// The first push is a suspension point. A show the person moves while it is in flight keeps the person's group through the
    /// re-merge, and the retry pushes it.
    func test_assignments_versionConflict_keepsWhatThePersonMovedDuringThePush() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let client = spy(server: [], version: 7)
        client.assignmentOutcomes = [
            .versionConflict(assignmentsVersion: 9, serverAssignments: rows([(urlA, "S2")])),
            .success(assignmentsVersion: 10),
        ]
        client.duringAssignmentPush = { [self] in manager.setGroupFromUser("S1", for: [podcastB]) }

        await sync(client)

        XCTAssertEqual(client.pushedAssignments.last, rows([(urlA, "S2"), (urlB, "S1")]), "the retry carries the person's move")
        XCTAssertEqual([podcastA.groupId, podcastB.groupId], ["S2", "S1"])
        XCTAssertEqual(savedBase, [urlA: "S2", urlB: "S1"])
    }

    // MARK: - Payload shape

    /// One row per feed URL, and no group this device does not hold.
    func test_assignments_pushedPayload_hasOneRowPerUrl_andNoUnknownGroup() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S2"
        let kept = "https://kept.example.com/feed.xml"
        let dangling = "https://dangling.example.com/feed.xml"
        let client = spy(server: [(urlA, "S1"), (kept, "S2"), (dangling, "S9")], version: 4)

        await sync(client)

        let pushed = client.pushedAssignments.last ?? []
        XCTAssertEqual(pushed, rows([(urlA, "S1"), (urlB, "S2"), (kept, "S2")]),
                       "one row per URL, sorted, the server's row for a group not held here dropped")
        XCTAssertEqual(Set(pushed.map(\.podcastUrl)).count, pushed.count)
        XCTAssertTrue(pushed.allSatisfy { ["S1", "S2"].contains($0.groupId ?? "") })
    }

    /// The server keys a row by feed URL, so it never sends two; a repeat must still not trap the merge.
    func test_assignments_duplicateServerRows_doNotTrap() async {
        let client = spy(server: [(urlA, "S1"), (urlA, "S2")])

        await sync(client)

        XCTAssertNotNil(savedBase, "the sync settled")
    }

    /// Review Focus 3: a feed URL spelled differently on the web.
    func test_assignments_foreignRow_survivesThePush() async {
        podcastA.groupId = "S1"
        let foreign = "http://a.example.com/feed.xml"
        let client = spy(server: [(foreign, "S2")], version: 5)

        await sync(client)

        XCTAssertEqual(client.pushedAssignments, [rows([(foreign, "S2"), (urlA, "S1")])],
                       "the web's row survives untouched beside iOS's own")
        XCTAssertEqual(podcastA.groupId, "S1", "and iOS's folder stays")
        XCTAssertEqual(savedBase, [urlA: "S1"], "the foreign row is the server's to keep, not part of the base")
    }

    /// A show the web put in a folder reaches this device one sync after its assignment row (its feed failed to fetch, or the
    /// subscription arrived late). It is new here and ungrouped here, so it takes the server's folder; the earlier sync must
    /// not have recorded the row as something this device agreed to, or the next push would remove the folder.
    func test_assignments_aShowThatArrivesAfterItsServerRow_adoptsTheServersGroup() async throws {
        let late = "https://late.example.com/feed.xml"
        podcastA.groupId = "S1"
        let client = spy(server: [(late, "S2")], version: 5)
        await sync(client)
        XCTAssertEqual(savedBase, [urlA: "S1"], "precondition: the late show is not subscribed yet, so it is not in the base")

        let latePodcast = try subscribe(late)
        client.callOrder = []
        client.assignmentsToReturn = rows([(urlA, "S1"), (late, "S2")])
        client.assignmentsVersionToReturn = 6
        await sync(client)

        XCTAssertEqual(latePodcast.groupId, "S2", "the show takes the web's folder")
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "and nothing is pushed away")
        XCTAssertEqual(savedBase, [urlA: "S1", late: "S2"])
    }

    // MARK: - Per-profile state

    func test_assignments_baseIsPerLocalProfile_andClearedWithTheProfile() async {
        podcastA.groupId = "S1"
        let otherProfileKey = "groupAssignmentsBase_local-other-\(UUID().uuidString)_\(profileName)"
        UserDefaults.standard.set(Data("{}".utf8), forKey: otherProfileKey)
        extraDefaultsKeys.append(otherProfileKey)
        let secondWireName = "\(profileName)-fork"
        extraDefaultsKeys.append(baseKey(profileName: secondWireName, localProfileId: localProfileId))
        extraDefaultsKeys.append("groupsBase_\(secondWireName)")
        extraDefaultsKeys.append("groupsPullCompleted_\(secondWireName)")
        extraDefaultsKeys.append("groupsVersion_\(secondWireName)")
        extraDefaultsKeys.append("groupsStateOwner_\(secondWireName)")
        extraDefaultsKeys.append("groupsSeenFromServer_\(localProfileId)_\(secondWireName)")

        await sync(spy())
        await manager.syncGroupsPushThenPull(profileName: secondWireName, localProfileId: localProfileId, client: spy())

        XCTAssertNotNil(UserDefaults.standard.data(forKey: baseKey(profileName: profileName, localProfileId: localProfileId)))
        XCTAssertNotNil(UserDefaults.standard.data(forKey: baseKey(profileName: secondWireName, localProfileId: localProfileId)),
                        "one base per wire profile")

        UserDefaults.standard.set(true, forKey: flagKey(localProfileId: localProfileId))
        manager.clearProfileData(profileId: localProfileId)

        XCTAssertNil(UserDefaults.standard.object(forKey: baseKey(profileName: profileName, localProfileId: localProfileId)))
        XCTAssertNil(UserDefaults.standard.object(forKey: baseKey(profileName: secondWireName, localProfileId: localProfileId)))
        XCTAssertNil(UserDefaults.standard.object(forKey: flagKey(localProfileId: localProfileId)))
        XCTAssertNotNil(UserDefaults.standard.object(forKey: otherProfileKey), "another profile's base is not touched")
    }

    /// Store recovery deletes the `Podcast` rows, so every `groupId` comes back nil while the base still names the old
    /// folders. Left in place, the merge would read every show as ungrouped here and push the removals.
    func test_assignments_storeRecovery_clearsTheBase_soTheServersFoldersComeBack() async {
        podcastA.groupId = "S1"
        podcastB.groupId = "S1"
        let client = spy(server: [], version: 3)
        await sync(client)
        XCTAssertNotNil(savedBase, "precondition: the first sync settled a base")
        UserDefaults.standard.set(true, forKey: flagKey(localProfileId: localProfileId))

        // What recovery leaves: no group on any show, and no subscription URLs.
        podcastA.groupId = nil
        podcastB.groupId = nil
        YourPodsApp.clearSyncStateForStoreRecovery()

        XCTAssertNil(UserDefaults.standard.object(forKey: baseKey(profileName: profileName, localProfileId: localProfileId)))
        XCTAssertNil(UserDefaults.standard.object(forKey: flagKey(localProfileId: localProfileId)))

        manager.associateWithCurrentProfile(url: urlA)
        manager.associateWithCurrentProfile(url: urlB)
        manager.loadSubscriptions()
        client.callOrder = []
        client.assignmentsToReturn = rows([(urlA, "S1"), (urlB, "S1")])
        client.assignmentsVersionToReturn = 4
        await sync(client)

        XCTAssertEqual([podcastA.groupId, podcastB.groupId], ["S1", "S1"], "the server's folders come back")
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "and no removal is pushed")
    }
}

/// Which local folders the server's group list may remove (the rule agreed with the server): a folder this device has seen in a complete read of the server's list, and
/// that a later complete read omits, was deleted elsewhere and is removed here. A folder no read has shown is new, and is kept.
/// A failed or unreadable read removes nothing, and a device with no record of what it has seen removes nothing on its first
/// read. Every test drives `syncGroupsPushThenPull` with a spy client.
@MainActor
final class GroupsServerIdentitySyncTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var profileName = ""
    private var localProfileId = ""
    private var settingsSuite: String?

    private let urlA = "https://identity-a.example.com/feed.xml"

    override func setUp() async throws {
        try await super.setUp()
        let suffix = UUID().uuidString
        profileName = "wire-identity-\(suffix)"
        localProfileId = "local-identity-\(suffix)"
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
        UserDefaults.standard.set(localProfileId, forKey: "activeProfileId")
    }

    override func tearDown() async throws {
        removeIdentityState()
        if let settingsSuite { UserDefaults(suiteName: settingsSuite)?.removePersistentDomain(forName: settingsSuite) }
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func removeIdentityState() {
        let defaults = UserDefaults.standard
        for key in ["podcastGroups_\(localProfileId)", "subscriptionUrls_\(localProfileId)",
                    "groupsBase_\(profileName)", "groupsPullCompleted_\(profileName)", "groupsVersion_\(profileName)",
                    "groupsDeliberatelyEmptied_\(localProfileId)", "groupAssignmentsBase_\(localProfileId)_\(profileName)",
                    "groupAssignmentsDeliberatelyEmptied_\(localProfileId)", "groupAssignmentsDeletedGroups_\(localProfileId)",
                    "automaticGroupAssignments_\(localProfileId)", "automaticGroupFolders_\(localProfileId)", seenKey,
                    "pendingSubscriptionAdds_\(localProfileId)", "pendingSubscriptionRemovals_\(localProfileId)",
                    "groupsStateOwner_\(profileName)", "activeProfileId"] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Clears this identity's state and starts a fresh one, for a table-driven test whose rows each need a new device.
    private func startFreshIdentity() {
        removeIdentityState()
        let suffix = UUID().uuidString
        profileName = "wire-identity-\(suffix)"
        localProfileId = "local-identity-\(suffix)"
        UserDefaults.standard.set(localProfileId, forKey: "activeProfileId")
    }

    // MARK: - Helpers

    /// The record of the group ids this device has seen in a complete read, for this local profile and wire profile.
    private var seenKey: String { "groupsSeenFromServer_\(localProfileId)_\(profileName)" }

    private func group(_ id: String, _ name: String, _ sortOrder: Int = 0) -> ProGroup {
        ProGroup(id: id, name: name, sortOrder: sortOrder, iconName: nil, colorHex: nil)
    }

    private func localGroups() -> [PodcastGroup] { PodcastGroup.loadGroups(forProfileId: localProfileId) }

    private func saveLocal(_ groups: [ProGroup]) {
        PodcastGroup.saveGroups(groups.map {
            PodcastGroup(id: $0.id, name: $0.name, sortOrder: $0.sortOrder, iconName: $0.iconName, colorHex: $0.colorHex)
        }, forProfileId: localProfileId)
    }

    /// A spy whose server holds `groups` at `version`.
    private func server(_ groups: [ProGroup], version: Int64? = 1) -> SpyGroupsProClient {
        let spy = SpyGroupsProClient()
        spy.groupsToReturn = groups
        spy.groupsVersionToReturn = version
        return spy
    }

    private func sync(_ client: SpyGroupsProClient) async {
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, client: client)
    }

    /// A sync that pushes `groups` and reads them back: the device then holds a confirmed base and has seen each of them.
    private func settle(_ groups: [ProGroup]) async {
        saveLocal(groups)
        await sync(server(groups))
    }

    private func subscribe(_ url: String) throws -> Podcast {
        let podcast = Podcast(url: url, title: url)
        context.insert(podcast)
        try context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    /// Makes `account` the active profile's account, through a settings store of the test's own.
    private func signIn(_ account: String) throws {
        let name = settingsSuite ?? "GroupsServerIdentitySyncTests.\(UUID().uuidString)"
        settingsSuite = name
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let profile = ServerProfile(id: localProfileId, name: "Pro", baseUrl: "https://api.yourpods.app", username: account,
                                    deviceId: "test-device", profileType: .yourpodsPro, proProfileName: profileName)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(localProfileId, forKey: "activeProfileId")
        manager.settingsManager = SettingsManager.withTestAccounts(defaults: defaults)
    }

    // MARK: - Absence after a complete read is the delete

    func test_aFolderTheServerNoLongerHolds_isRemoved_andItsShowFallsBackToUngrouped() async throws {
        let show = try subscribe(urlA)
        await settle([group("G", "News"), group("H", "Comedy", 1)])
        show.groupId = "G"
        try context.save()

        let client = server([group("H", "Comedy", 1)], version: 2)
        await sync(client)

        XCTAssertFalse(client.callOrder.contains("syncGroups"), "precondition: nothing changed here, so only the read acts")
        XCTAssertEqual(localGroups().map(\.id), ["H"], "a folder deleted on another device is removed here")
        XCTAssertEqual(PodcastGroup.grouping(of: [show], groups: localGroups()).ungrouped.map(\.url), [urlA],
                       "and its show is listed as ungrouped")
    }

    /// The removal hands the show to the assignments merge, which reads a folder the base named and this device no longer
    /// holds as "not edited here": the show takes the server's row, and nothing is pushed over it.
    func test_aShowInARemovedFolder_takesTheServersAssignment_andNothingIsPushedOverIt() async throws {
        let show = try subscribe(urlA)
        show.groupId = "G"
        try context.save()
        let first = server([group("G", "News"), group("H", "Comedy", 1)])
        first.assignmentsToReturn = []
        first.assignmentsVersionToReturn = 1
        saveLocal([group("G", "News"), group("H", "Comedy", 1)])
        await sync(first)
        XCTAssertEqual(first.pushedAssignments, [[ProGroupAssignment(podcastUrl: urlA, groupId: "G")]],
                       "precondition: the assignment settled under G")

        // Another device deleted G and moved the show to H.
        let client = server([group("H", "Comedy", 1)], version: 2)
        client.assignmentsToReturn = [ProGroupAssignment(podcastUrl: urlA, groupId: "H")]
        client.assignmentsVersionToReturn = 2
        await sync(client)

        XCTAssertEqual(show.groupId, "H")
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"), "the merge equals the server's rows")
    }

    func test_aFolderNoReadHasShownYet_isKept_whenTheServerOmitsIt() async {
        await settle([group("G", "News")])
        saveLocal([group("G", "News"), group("N", "New here", 1)])

        await sync(server([group("G", "News")], version: 2))

        XCTAssertEqual(Set(localGroups().map(\.id)), ["G", "N"], "a folder made here that no read has shown is new, and is kept")
    }

    func test_theFirstReadWithNoRecord_removesNothing_andTheNextRemovesOnlyWhatItSaw() async {
        // An upgrading device: a confirmed base and a completed pull, but nothing recorded about what it has seen.
        await settle([group("G", "News"), group("H", "Comedy", 1)])
        UserDefaults.standard.removeObject(forKey: seenKey)

        await sync(server([group("H", "Comedy", 1)], version: 2))
        XCTAssertEqual(Set(localGroups().map(\.id)), ["G", "H"], "with no record, the first read deletes nothing")

        await sync(server([], version: 3))
        XCTAssertEqual(localGroups().map(\.id), ["G"], "the next read removes the folder the first one saw, and only that one")
    }

    func test_aFailedOrUnreadableRead_removesNothing() async {
        struct PullFailed: Error {}
        await settle([group("G", "News")])

        let failing = server([], version: 2)
        failing.getGroupsError = PullFailed()
        await sync(failing)
        let unreadable = server([], version: 2)
        unreadable.groupsResponseIsUndecodable = true
        await sync(unreadable)
        XCTAssertEqual(localGroups().map(\.id), ["G"], "neither a failed read nor an unreadable one is the server's list")

        await sync(server([], version: 2))
        XCTAssertEqual(localGroups().map(\.id), [], "a complete read that omits the folder still removes it afterwards")
    }

    func test_aConflictBodyThatOmitsASeenFolder_removesIt_keepsTheNewOne_andTheRetryDoesNotResurrectIt() async {
        await settle([group("G", "News"), group("H", "Comedy", 1)])
        saveLocal([group("G", "News"), group("H", "Comedy", 1), group("N", "New here", 2)])
        let client = server([], version: 2)
        client.outcomeToReturn = .versionConflict(groupsVersion: 9, serverGroups: [group("H", "Comedy", 1)])

        await sync(client)
        XCTAssertEqual(Set(localGroups().map(\.id)), ["H", "N"], "the body omits G, so it was deleted elsewhere; N is this device's change")

        client.outcomeToReturn = .success(groupsVersion: 10)
        client.groupsToReturn = [group("H", "Comedy", 1), group("N", "New here", 2)]
        await sync(client)
        XCTAssertEqual(Set(client.pushedGroups?.map(\.id) ?? []), ["H", "N"], "the next push does not send G back")
        XCTAssertEqual(client.pushedBaseVersions.last ?? nil, 9)
    }

    /// A 409 on the groups push is a read only when it is a `version_conflict` whose `groups` list is non-empty (an
    /// older server answers a failed read-back with an empty list). Anything else is confirmed
    /// with one `GET /groups` in the same sync, applied as a complete read that supplies the version. Until a read lands,
    /// nothing is removed, no version is saved from the 409, and the next sync reads before it pushes.
    func test_a409OnTheGroupsPush_isAReadOnlyWithANonEmptyList_andAnythingElseIsConfirmedByARead() async {
        struct PullFailed: Error {}
        let g = group("G", "News"), h = group("H", "Comedy", 1), n = group("N", "New here", 2), w = group("W", "Web", 3)
        struct Row {
            let name: String
            var settled: [ProGroup]
            var localAfter: [ProGroup]
            let outcome: GroupsSyncOutcome
            var serverOnRead: [ProGroup]
            var readFails = false
            var readIsUndecodable = false
            var cancelDuring: String?
            let local: Set<String>
            let version: Int64?
            let pullMarked: Bool
            let calls: [String]
            var nextSyncReadsFirst = false
        }
        let afterRead = ["syncGroups", "getGroups", "getGroupAssignments"]
        let rows: [Row] = [
            Row(name: "unchanged: a non-empty list is a read, removes the seen folder it omits, and supplies the version",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: [h]),
                serverOnRead: [g, h], local: ["H", "N"], version: 9, pullMarked: true,
                calls: ["syncGroups", "getGroupAssignments"]),
            Row(name: "an empty list while seen folders are held: the read that confirms it keeps what it lists",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [g, h], local: ["G", "H", "N"], version: 12, pullMarked: true, calls: afterRead),
            Row(name: "an empty list while seen folders are held: the read that confirms it removes a seen folder it omits",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [h], local: ["H", "N"], version: 12, pullMarked: true, calls: afterRead),
            // A confirming read that is itself empty is the server's word (a failed read is always a 5xx, never an
            // empty 200), so the seen folders are gone there and only the one this device made is kept.
            Row(name: "an empty list and the confirming read is empty too: the seen folders go, the one made here stays",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [], local: ["N"], version: 12, pullMarked: true, calls: afterRead),
            Row(name: "a null or absent list is not a read either: confirmed the same way",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: nil),
                serverOnRead: [h], local: ["H", "N"], version: 12, pullMarked: true, calls: afterRead),
            Row(name: "an empty list while no folder has been seen: confirmed too, so the web's folder is adopted",
                settled: [], localAfter: [n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [w], local: ["N", "W"], version: 12, pullMarked: true, calls: afterRead),
            Row(name: "an empty list and the confirming read fails: nothing removed or saved, and the next sync reads first",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [], readFails: true, local: ["G", "H", "N"], version: 1, pullMarked: false,
                calls: ["syncGroups", "getGroups"], nextSyncReadsFirst: true),
            Row(name: "a null list and the confirming read cannot be decoded: the same",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: nil),
                serverOnRead: [], readIsUndecodable: true, local: ["G", "H", "N"], version: 1, pullMarked: false,
                calls: ["syncGroups", "getGroups"], nextSyncReadsFirst: true),
            Row(name: "a cancel during the confirming read: nothing applied or saved, and the next sync reads first",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [h], cancelDuring: "getGroups", local: ["G", "H", "N"], version: 1, pullMarked: false,
                calls: ["syncGroups", "getGroups"], nextSyncReadsFirst: true),
            Row(name: "a cancel during the push that conflicts: no read, nothing recorded",
                settled: [g, h], localAfter: [g, h, n], outcome: .versionConflict(groupsVersion: 9, serverGroups: []),
                serverOnRead: [h], cancelDuring: "syncGroups", local: ["G", "H", "N"], version: 1, pullMarked: true,
                calls: ["syncGroups"]),
            Row(name: "empty_replace_refused is never a read: no version saved from it, and a failed read removes nothing",
                settled: [g, h], localAfter: [], outcome: .emptyReplaceRefused(groupsVersion: 4, count: 2),
                serverOnRead: [], readFails: true, local: [], version: 1, pullMarked: true,
                calls: ["syncGroups", "getGroups"]),
            // The read that follows a refusal is where the version comes from, never the refusal's (4).
            Row(name: "empty_replace_refused then a read that lands: the read's version is saved, and its folders adopted",
                settled: [g, h], localAfter: [], outcome: .emptyReplaceRefused(groupsVersion: 4, count: 2),
                serverOnRead: [g, h], local: ["G", "H"], version: 12, pullMarked: true, calls: afterRead),
        ]

        for row in rows {
            startFreshIdentity()
            await settle(row.settled)
            saveLocal(row.localAfter)
            let client = server(row.serverOnRead, version: 12)
            client.outcomeToReturn = row.outcome
            if row.readFails { client.getGroupsError = PullFailed() }
            client.groupsResponseIsUndecodable = row.readIsUndecodable
            client.cancelDuring = row.cancelDuring

            await Task { await sync(client) }.value

            XCTAssertEqual(client.callOrder, row.calls, row.name)
            XCTAssertEqual(Set(localGroups().map(\.id)), row.local, row.name)
            XCTAssertEqual((UserDefaults.standard.object(forKey: "groupsVersion_\(profileName)") as? NSNumber)?.int64Value,
                           row.version, "\(row.name) — the version saved")
            XCTAssertEqual(UserDefaults.standard.bool(forKey: "groupsPullCompleted_\(profileName)"), row.pullMarked,
                           "\(row.name) — the pull mark")

            guard row.nextSyncReadsFirst else { continue }
            let next = server([g, h], version: 12)
            next.outcomeToReturn = .success(groupsVersion: 13)
            await sync(next)
            XCTAssertEqual(next.callOrder.first, "getGroups", "\(row.name) — nothing is pushed before a read lands")
            XCTAssertEqual(next.pushedBaseVersions, [12], "\(row.name) — and the push carries that read's version")
        }
    }

    /// A cancel that lands after the conflict, before the confirming read, ends the cycle with no read, nothing applied
    /// and nothing recorded. The write that follows the conflict is the pull mark's clear, and `didChangeNotification` is
    /// posted synchronously on the writing thread, so the cancel is delivered from it. Without the guard the read still runs
    /// (the guard after it then discards it), so the call order is what tells the two apart.
    func test_aCancelBetweenAnEmptyConflictAndTheConfirmingRead_readsNothing_andTheNextSyncReadsFirst() async {
        let g = group("G", "News"), h = group("H", "Comedy", 1), n = group("N", "New here", 2)
        await settle([g, h])
        saveLocal([g, h, n])
        let client = server([h], version: 12)
        client.outcomeToReturn = .versionConflict(groupsVersion: 9, serverGroups: [])
        let pullMarkKey = "groupsPullCompleted_\(profileName)"
        let cancelBox = CancelBox()
        let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                              queue: nil) { _ in
            // Posted on the writing thread: the sync's writes are on the main actor, which also owns `callOrder`.
            guard Thread.isMainThread else { return }
            if client.callOrder.contains("syncGroups"), !UserDefaults.standard.bool(forKey: pullMarkKey) { cancelBox.task?.cancel() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        cancelBox.task = Task { await sync(client) }
        await cancelBox.task?.value

        XCTAssertEqual(cancelBox.task?.isCancelled, true, "precondition: the cancel landed")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: pullMarkKey), "precondition: the conflict was handled and dropped the pull mark")
        XCTAssertEqual(client.callOrder, ["syncGroups"], "no confirming read after the cancel, and nothing pushed again")
        XCTAssertEqual(Set(localGroups().map(\.id)), ["G", "H", "N"], "nothing removed")
        XCTAssertEqual((UserDefaults.standard.object(forKey: "groupsVersion_\(profileName)") as? NSNumber)?.int64Value, 1,
                       "no version saved")

        let next = server([g, h], version: 12)
        next.outcomeToReturn = .success(groupsVersion: 13)
        await sync(next)
        XCTAssertEqual(next.callOrder.first, "getGroups", "the next sync reads before it pushes")
        XCTAssertEqual(next.pushedBaseVersions, [12], "and the push carries that read's version")
    }

    /// The intent to send an empty replace belongs to the person's act, and is re-derived from the merged list
    /// after every full read. A deliberate empty push that meets an empty-list conflict
    /// whose confirming read fails leaves the pull mark dropped and the intent recorded. The next sync's first read adopts the
    /// server's groups, so the intent no longer describes the list: nothing is pushed, and `allowEmpty` is not sent on a
    /// non-empty set. (Before the fix the redundant push went out with `allowEmpty: true` and only then spent the flag.)
    func test_aDeliberateEmptyIntent_isReDerivedByTheFirstReadAfterAFailedConfirmingRead() async {
        struct PullFailed: Error {}
        let g = group("G", "News"), h = group("H", "Comedy", 1)
        await settle([g, h])
        saveLocal([])
        manager.recordGroupsDeliberatelyEmptied(profileId: localProfileId)
        let first = server([g, h], version: 12)
        first.outcomeToReturn = .versionConflict(groupsVersion: 9, serverGroups: [])
        first.getGroupsError = PullFailed()
        await sync(first)
        XCTAssertEqual(first.callOrder, ["syncGroups", "getGroups"], "precondition: the empty push conflicted and its confirming read failed")
        XCTAssertEqual(first.pushedAllowEmptyValues, [true], "precondition: it was the deliberate empty push")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "groupsPullCompleted_\(profileName)"), "precondition: the pull mark was dropped")

        let next = server([g, h], version: 12)
        next.outcomeToReturn = .success(groupsVersion: 13)
        await sync(next)

        XCTAssertEqual(Set(localGroups().map(\.id)), ["G", "H"], "precondition: the first read adopted the server's groups")
        XCTAssertEqual(next.callOrder, ["getGroups", "getGroupAssignments"], "the read re-derived the intent from the merged list: nothing is pushed")
        XCTAssertEqual(next.pushedAllowEmptyValues, [], "no push, so no allowEmpty on a non-empty set")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "groupsDeliberatelyEmptied_\(localProfileId)"), "and the intent is spent")
    }

    func test_theRecord_belongsToOneAccount_andGoesWithTheProfile() async throws {
        try signIn("a@example.com")
        await settle([group("G", "News"), group("H", "Comedy", 1)])
        XCTAssertNotNil(UserDefaults.standard.object(forKey: seenKey), "precondition: the read was recorded")

        // The same local profile and wire name, signed in to another account.
        try signIn("b@example.com")
        await sync(server([group("H", "Comedy", 1)], version: 2))
        XCTAssertEqual(Set(localGroups().map(\.id)), ["G", "H"], "account A's record says nothing about account B's server")

        manager.clearProfileData(profileId: localProfileId)
        XCTAssertNil(UserDefaults.standard.object(forKey: seenKey), "the record goes with the profile")
    }

    /// Group sync is Pro only: a Sync-tier account reads nothing, so it removes nothing.
    func test_aSyncTierAccount_readsNothing_andRemovesNothing() async throws {
        try signIn("a@example.com")
        await settle([group("G", "News")])
        manager.settingsManager?.recordProVerdict(isPro: false)
        let client = server([], version: 2)

        await sync(client)

        XCTAssertEqual(client.callOrder, [], "no group request from an account that is not Pro")
        XCTAssertEqual(localGroups().map(\.id), ["G"])
    }
}

/// A feed whose only category is `category`, so following it files the show by genre.
private struct IdentityGenreFeed: FeedFetching {
    let category: String

    func fetchFeed(url feedUrl: String, authHeader: String?) async throws
        -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        (ParsedPodcast(title: "Show", categories: [category]), [])
    }
}

// MARK: - A genre folder made here adopts the server's folder of the same name

/// The rule agreed with the server: a client that creates a group
/// automatically first matches it by exact name against the pulled list and adopts the server's id, the lowest id when several
/// share the name. Here that is a genre folder automatic filing created, which no push has sent and no read has shown: its shows
/// move to the server's folder, and the local folder is never pushed. A folder a person made is never merged by name.
extension GroupsServerIdentitySyncTests {

    /// Follows `url`, whose feed's genre is `genre`, through the ordinary subscribe path, which files it by genre.
    private func follow(_ url: String, genre: String) async throws -> Podcast {
        let settings = manager.settingsManager
        manager = PodcastManager(modelContext: context, feedFetcher: IdentityGenreFeed(category: genre))
        manager.settingsManager = settings
        try await manager.addSubscription(url: url)
        return try XCTUnwrap(manager.subscriptions.first { $0.url == url })
    }

    private func genreFolder(_ name: String) throws -> PodcastGroup {
        try XCTUnwrap(localGroups().first { $0.name == name }, "precondition: filing made the \(name) folder")
    }

    func test_scenarioA_aGenreFolderMadeHere_adoptsTheServersFolderOfThatName_beforeItIsEverPushed() async throws {
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        // A folder the listener made here too, so the cycle has something of its own to push.
        PodcastGroup.saveGroups(localGroups() + [PodcastGroup(id: "mine", name: "Mine", sortOrder: 3)], forProfileId: localProfileId)
        let client = server([group("b-tech", "Technology", 1), group("a-tech", "Technology", 2), group("news", "News")], version: 4)
        client.replacesOnPush = true
        client.assignmentsToReturn = []
        client.assignmentsVersionToReturn = 1

        await sync(client)

        XCTAssertEqual(show.groupId, "a-tech", "the show moves to the server's folder, the lower id of the two")
        XCTAssertFalse(localGroups().contains { $0.id == starter.id }, "the folder made here is gone")
        let pushed = client.pushedGroups?.map(\.id) ?? []
        XCTAssertFalse(pushed.contains(starter.id), "and is never pushed")
        XCTAssertEqual(pushed.count, Set(pushed).count, "no group id twice in a push")
        XCTAssertEqual(Array(client.callOrder.prefix(2)), ["getGroups", "syncGroups"], "the server's list is read before the push")
        // A device that never completed a read pulls first, and its push carries that read's version.
        XCTAssertEqual(client.pushedBaseVersions, [4], "the push carries the version of the read before it")
        XCTAssertEqual(Set(pushed), ["a-tech", "b-tech", "news", "mine"])
        XCTAssertEqual(Set(client.groupsToReturn.map(\.id)), ["a-tech", "b-tech", "news", "mine"],
                       "the server's other folders survive the push (a versionless push would have replaced them)")
        XCTAssertEqual(client.pushedAssignments, [[ProGroupAssignment(podcastUrl: urlA, groupId: "a-tech")]],
                       "the show's assignment names the server's folder")
    }

    /// The sync contract: "lowest id" compares ids ASCII-lowercased in byte order, so an uppercase iOS id and a
    /// lowercase web id order the same way on every client and on the server.
    func test_theLowestIdAmongTwins_comparesIdsCaseInsensitively() async throws {
        let show = try await follow(urlA, genre: "Technology")
        let client = server([group("B0000000-IOS", "Technology", 1), group("a0000000-web", "Technology", 2)], version: 4)

        await sync(client)

        XCTAssertEqual(show.groupId, "a0000000-web", "\"a0…\" precedes \"B0…\" once lowercased")
    }

    /// Rule 1 matches the exact stored name: byte for byte, as the server and the web compare it. A name that Swift reads as
    /// equal under Unicode canonical equivalence (NFC "é" against NFD "e" + U+0301) is another name.
    func test_aTwinIsMatchedByTheExactStoredName_byteForByte() async throws {
        let show = try await follow(urlA, genre: "Caf\u{00E9}")
        let starter = try genreFolder("Caf\u{00E9}")
        let client = server([group("a-cafe", "Cafe\u{0301}")], version: 4)

        await sync(client)

        XCTAssertEqual(show.groupId, starter.id, "a decomposed name is not the stored name")
    }

    func test_aFolderMadeByHand_isNotMergedByName_evenAfterFilingPutsAShowInIt() async throws {
        let handFiled = try subscribe("https://identity-hand.example.com/feed.xml")
        saveLocal([group("hand", "Technology")])
        handFiled.groupId = "hand"
        try context.save()
        let filed = try await follow(urlA, genre: "Technology")
        XCTAssertEqual(filed.groupId, "hand", "precondition: filing used the folder the person made")
        UserDefaults.standard.set(true, forKey: "groupsPullCompleted_\(profileName)")   // a device that has read the list before
        let client = server([group("a-tech", "Technology")], version: 4)

        await sync(client)

        XCTAssertEqual(client.callOrder.first, "syncGroups", "nothing to fold, so no read before the push")
        XCTAssertTrue(client.pushedGroups?.contains { $0.id == "hand" } ?? false, "the person's folder is pushed as it is")
        XCTAssertTrue(localGroups().contains { $0.id == "hand" })
        XCTAssertEqual(handFiled.groupId, "hand")
    }

    func test_aGenreFolderAlreadyPushed_isNotFolded() async throws {
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        await sync(server([], version: 1))
        let starterOnServer = group(starter.id, starter.name, starter.sortOrder)

        await sync(server([starterOnServer, group("a-tech", "Technology", 1)], version: 2))

        XCTAssertEqual(show.groupId, starter.id, "a folder the server accepted is no longer this rule's to merge")
        XCTAssertTrue(localGroups().contains { $0.id == starter.id })
    }

    func test_aServerFolderRenamedToTheGenre_takesTheShow_andThePushNamesItOnce() async throws {
        await settle([group("T", "Tech")])
        saveLocal([group("T", "Tech"), group("M", "Mine", 1)])   // a change of this device's own, so the cycle pushes
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        XCTAssertNotEqual(starter.id, "T", "precondition: filing made a folder of its own")
        let client = server([group("T", "Technology")], version: 2)

        await sync(client)

        XCTAssertEqual(show.groupId, "T")
        XCTAssertEqual(client.pushedGroups?.map(\.id), ["T", "M"], "the folder this device already holds is not added twice")
        XCTAssertEqual(localGroups().map(\.id), ["T", "M"])
    }

    func test_aConflictBodyWithTheGenresFolder_foldsTheFolderMadeHere_andTheRetryDoesNotSendIt() async throws {
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        let client = server([group("news", "News")], version: 3)
        client.outcomeToReturn = .versionConflict(groupsVersion: 5,
                                                  serverGroups: [group("news", "News"), group("a-tech", "Technology", 1)])

        await sync(client)
        XCTAssertEqual(show.groupId, "a-tech", "another device made the folder between the read and the push")
        XCTAssertFalse(localGroups().contains { $0.id == starter.id })

        client.outcomeToReturn = .success(groupsVersion: 6)
        client.groupsToReturn = [group("news", "News"), group("a-tech", "Technology", 1)]
        await sync(client)
        XCTAssertEqual(Set(client.pushedGroups?.map(\.id) ?? []), ["news", "a-tech"])
    }

    /// The twin re-match on a conflict with no group list runs against the confirming read's list. The read before
    /// the push showed no twin; the folder was made on the web after it; the push answers an empty-list conflict; the read that
    /// confirms it lists the twin. The conflicting push itself carried the folder made here, so "no second folder" is what the
    /// retry sends.
    func test_anEmptyConflictBody_foldsTheFolderMadeHere_intoATwinOnlyTheConfirmingReadLists() async throws {
        await settle([group("news", "News")])
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        let client = server([group("news", "News")], version: 3)
        client.groupsToReturnForGetCall = [2: [group("news", "News"), group("a-tech", "Technology", 1)]]
        client.outcomeToReturn = .versionConflict(groupsVersion: 5, serverGroups: [])

        await sync(client)

        XCTAssertEqual(Array(client.callOrder.prefix(3)), ["getGroups", "syncGroups", "getGroups"],
                       "precondition: the read before the push showed no twin, and the conflict was confirmed by a second read")
        XCTAssertTrue(client.pushedGroups?.contains { $0.id == starter.id } == true, "precondition: the push carried the folder made here")
        XCTAssertEqual(show.groupId, "a-tech", "the show moves to the folder only the confirming read lists")
        XCTAssertFalse(localGroups().contains { $0.id == starter.id }, "the folder made here is gone")
        XCTAssertEqual(Set(localGroups().map(\.id)), ["news", "a-tech"])

        client.outcomeToReturn = .success(groupsVersion: 6)
        client.groupsToReturnForGetCall = [:]
        client.groupsToReturn = [group("news", "News"), group("a-tech", "Technology", 1)]
        await sync(client)
        XCTAssertEqual(client.pushedGroups?.map(\.id).sorted(), ["a-tech", "news"], "no second Technology folder is pushed")
    }

    func test_whenTheReadBeforeThePushFails_nothingIsPushed_andTheFolderStays() async throws {
        struct PullFailed: Error {}
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        let failing = server([group("a-tech", "Technology")], version: 2)
        failing.getGroupsError = PullFailed()
        let unreadable = server([group("a-tech", "Technology")], version: 2)
        unreadable.groupsResponseIsUndecodable = true

        for client in [failing, unreadable] {
            await sync(client)
            XCTAssertEqual(client.callOrder, ["getGroups"], "the folder could have a twin there, so it is not pushed blind")
        }
        XCTAssertEqual(show.groupId, starter.id)
        XCTAssertTrue(localGroups().contains { $0.id == starter.id })
    }

    /// Group sync is Pro only: a Sync-tier account's filing stays local, and nothing is read or sent.
    func test_aSyncTierAccount_foldsNothing_andSendsNothing() async throws {
        try signIn("a@example.com")
        let show = try await follow(urlA, genre: "Technology")
        let starter = try genreFolder("Technology")
        manager.settingsManager?.recordProVerdict(isPro: false)
        let client = server([group("a-tech", "Technology")], version: 2)

        await sync(client)

        XCTAssertEqual(client.callOrder, [])
        XCTAssertEqual(show.groupId, starter.id)
        XCTAssertEqual(localGroups().map(\.id), [starter.id])
    }
}

// MARK: - Pull before push, and groups state that belongs to one account

/// The server's rule: no group push before the device's first successful full
/// read, and every push carries the `baseVersion` from that read. A versionless push is an unconditional full replace on the
/// server, so a device that has never read the list would replace every folder on the account. The groups base, version and
/// pull mark belong to the account (and local profile) they were written for: another account's are dropped, never merged.
extension GroupsServerIdentitySyncTests {

    private var ownerKey: String { "groupsStateOwner_\(profileName)" }
    private var groupsStateKeys: [String] {
        ["groupsBase_\(profileName)", "groupsVersion_\(profileName)", "groupsPullCompleted_\(profileName)"]
    }

    func test_aDeviceThatNeverPulled_readsFirst_andPushesWithThatReadsVersion_keepingTheServersFolders() async {
        saveLocal([group("M", "Made here")])
        let client = server([group("news", "News")], version: 4)
        client.replacesOnPush = true

        await sync(client)

        XCTAssertEqual(Array(client.callOrder.prefix(2)), ["getGroups", "syncGroups"], "the first read comes before any push")
        XCTAssertEqual(client.pushedBaseVersions, [4], "the push carries the read's version")
        XCTAssertEqual(Set(client.groupsToReturn.map(\.id)), ["news", "M"], "the server's folder survives, and the new one lands")
        XCTAssertEqual(Set(localGroups().map(\.id)), ["news", "M"])
    }

    func test_aDeviceThatNeverPulled_pushesNothing_whenTheFirstReadFails() async {
        struct PullFailed: Error {}
        saveLocal([group("M", "Made here")])
        let failing = server([group("news", "News")], version: 4)
        failing.getGroupsError = PullFailed()
        let unreadable = server([group("news", "News")], version: 4)
        unreadable.groupsResponseIsUndecodable = true

        for client in [failing, unreadable] {
            await sync(client)
            XCTAssertEqual(client.callOrder, ["getGroups"], "no push before a successful full read")
        }
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "groupsPullCompleted_\(profileName)"), "and no read was recorded")
    }

    /// The pre-update shape: a base, a version and a pull mark with no owner. They are adopted by the account that syncs next,
    /// so a deletion made here and not yet pushed still goes out, conditioned on the version this device holds.
    func test_groupsStateWithNoOwner_isAdopted_andAPendingDeleteGoesOut() async throws {
        try signIn("a@example.com")
        saveLocal([group("G", "News")])
        UserDefaults.standard.set(try JSONEncoder().encode([group("G", "News"), group("H", "Comedy", 1)]),
                                  forKey: "groupsBase_\(profileName)")
        UserDefaults.standard.set(NSNumber(value: Int64(5)), forKey: "groupsVersion_\(profileName)")
        UserDefaults.standard.set(true, forKey: "groupsPullCompleted_\(profileName)")
        let client = server([group("G", "News"), group("H", "Comedy", 1)], version: 5)
        client.replacesOnPush = true

        await sync(client)

        XCTAssertEqual(client.callOrder.first, "syncGroups", "a device that has pulled keeps push-then-pull")
        XCTAssertEqual(client.pushedBaseVersions, [5])
        XCTAssertEqual(client.groupsToReturn.map(\.id), ["G"], "the deletion made here lands")
    }

    /// Account B on the same local profile and wire name: A's version, base and pull mark are dropped, so B's first sync reads
    /// B's list before it pushes. Kept, A's version could match B's counter and the push would replace B's folders.
    func test_groupsState_belongsToOneAccount_soAnotherAccountReadsBeforeItPushes() async throws {
        try signIn("a@example.com")
        let first = server([], version: 2)
        first.replacesOnPush = true
        saveLocal([group("G", "News"), group("H", "Comedy", 1)])
        await sync(first)
        XCTAssertEqual(first.groupsVersionToReturn, 3, "precondition: account A's server is at version 3")

        try signIn("b@example.com")
        saveLocal([group("G", "News"), group("H", "Comedy", 1), group("N", "New here", 2)])
        let accountB = server([group("web", "Made on the web")], version: 3)
        accountB.replacesOnPush = true
        await sync(accountB)

        XCTAssertEqual(accountB.callOrder.first, "getGroups", "account B has never been read on this device")
        XCTAssertEqual(accountB.pushedBaseVersions, [3], "the push carries the version account B's read returned")
        XCTAssertTrue(accountB.groupsToReturn.contains { $0.id == "web" }, "account B's folder made on the web survives")
    }

    /// Pins the Firebase UID the test's settings read, whatever the profile's username; nil means it cannot be read.
    private func pinUID(_ uid: String?) throws {
        let name = try XCTUnwrap(settingsSuite, "sign in first")
        try XCTUnwrap(UserDefaults(suiteName: name)).set(uid ?? "", forKey: SettingsManager.testFirebaseUIDKey)
    }

    /// What happens to the device's sign-in after a groups sync under one account.
    private enum Rebind: CaseIterable { case sameUIDNewName, otherUIDSameName, uidUnavailableThenBack }

    /// Signs in to account `a@example.com` as `uid-1`, then applies `rebind` (for `uidUnavailableThenBack`, the unreadable part).
    private func rebind(_ rebind: Rebind) throws {
        switch rebind {
        case .sameUIDNewName:
            try signIn("a.alias@example.com")
            try pinUID("uid-1")
        case .otherUIDSameName:
            try pinUID("uid-2")
        case .uidUnavailableThenBack:
            try pinUID(nil)
        }
    }

    /// The groups state (base, version, pull mark) is owned by the account's Firebase UID, not the sign-in name. A
    /// changed name is the same account: push-then-pull goes on against the version this device holds. Another UID under the
    /// same name is another account, which is read before any push. A UID that cannot be read syncs nothing and drops nothing,
    /// and is no switch once it reads again.
    func test_groupsState_isOwnedByTheFirebaseUID_notTheSignInName_table() async throws {
        for rebind in Rebind.allCases {
            let label = "\(rebind)"
            startFreshIdentity()
            if let suite = settingsSuite { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            settingsSuite = nil
            try signIn("a@example.com")
            try pinUID("uid-1")
            let account = server([], version: 2)
            account.replacesOnPush = true
            saveLocal([group("G", "News"), group("H", "Comedy", 1)])
            await sync(account)
            XCTAssertEqual(account.groupsVersionToReturn, 3, "\(label): precondition, the account's server is at version 3")

            try self.rebind(rebind)
            saveLocal([group("G", "News"), group("H", "Comedy", 1), group("N", "New here", 2)])
            let next = server(account.groupsToReturn, version: 3)
            next.replacesOnPush = true
            if rebind == .uidUnavailableThenBack {
                let keys = groupsStateKeys + [ownerKey, seenKey]
                let stateBefore = keys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }
                await sync(next)
                XCTAssertEqual(next.callOrder, [], "\(label): nothing is read or pushed while the UID cannot be read")
                XCTAssertEqual(keys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }, stateBefore,
                               "\(label): the groups state, its owner and the seen record are kept")
                try pinUID("uid-1")
            }
            await sync(next)

            if rebind == .otherUIDSameName {
                XCTAssertEqual(next.callOrder.first, "getGroups", "\(label): another account is read before any push")
            } else {
                XCTAssertEqual(next.callOrder.first, "syncGroups", "\(label): the same account keeps push-then-pull")
                XCTAssertEqual(next.pushedBaseVersions.first, 3, "\(label): against the version this device holds")
            }
        }
    }

    /// Review m8: a profile switch cancels the running sync before it changes the active profile, so a groups step that starts
    /// after the cancel (the stats upload it waits behind returned late) must claim nothing. Claiming then would drop the other
    /// account's groups state for a sync that sends nothing.
    func test_aGroupsSyncAlreadyCancelled_claimsNothing_dropsNothing_andSendsNothing() async throws {
        try signIn("a@example.com")
        try pinUID("uid-1")
        let account = server([], version: 2)
        account.replacesOnPush = true
        saveLocal([group("G", "News"), group("H", "Comedy", 1)])
        await sync(account)
        let keys = groupsStateKeys + [ownerKey, seenKey]
        let stateBefore = keys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }
        XCTAssertFalse(stateBefore.contains(nil), "precondition: the groups state, its owner and the seen record are stored")

        try pinUID("uid-2")
        let next = server([group("web", "Made on the web")], version: 7)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await self.sync(next)
        }
        await task.value

        XCTAssertEqual(next.callOrder, [], "a cancelled sync sends nothing")
        XCTAssertEqual(keys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }, stateBefore,
                       "and claims nothing: the first account's groups state and owner are not dropped")
    }

    /// Review m8: the groups account is the one the caller read beside the wire name and local profile id (before the stats
    /// upload), not whichever is active when the groups step starts.
    func test_theGroupsAccount_isTheOneTheCallerReadBesideTheBinding() async throws {
        try signIn("a@example.com")
        try pinUID("uid-1")
        let account = server([], version: 2)
        account.replacesOnPush = true
        saveLocal([group("G", "News"), group("H", "Comedy", 1)])
        await sync(account)
        let captured = try XCTUnwrap(manager.settingsManager?.activeSyncAccount)

        try pinUID("uid-2")
        saveLocal([group("G", "News"), group("H", "Comedy", 1), group("N", "New here", 2)])
        let next = server(account.groupsToReturn, version: 3)
        next.replacesOnPush = true
        await manager.syncGroupsPushThenPull(profileName: profileName, localProfileId: localProfileId, account: captured, client: next)

        XCTAssertEqual(next.callOrder.first, "syncGroups", "the account read with the binding is the one claimed: push-then-pull goes on")
        XCTAssertEqual(next.pushedBaseVersions.first, 3, "against the version this device holds for it")
    }

    /// The record of folders seen in a complete read: under a changed name it is still the account's, so a folder the
    /// account's list no longer holds is removed here; under another UID it says nothing about that account's server.
    func test_theSeenRecord_isOwnedByTheFirebaseUID_notTheSignInName_table() async throws {
        for rebind in [Rebind.sameUIDNewName, .otherUIDSameName] {
            let label = "\(rebind)"
            startFreshIdentity()
            if let suite = settingsSuite { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            settingsSuite = nil
            try signIn("a@example.com")
            try pinUID("uid-1")
            await settle([group("G", "News"), group("H", "Comedy", 1)])
            XCTAssertNotNil(UserDefaults.standard.object(forKey: seenKey), "\(label): precondition, the read was recorded")

            try self.rebind(rebind)
            await sync(server([group("H", "Comedy", 1)], version: 2))

            XCTAssertEqual(Set(localGroups().map(\.id)), rebind == .sameUIDNewName ? ["H"] : ["G", "H"],
                           "\(label): G was deleted on the account's server; only the account's own record removes it here")
        }
    }

    /// When the first read shows the server already holds exactly this device's list, there is nothing to push, and the read
    /// was the cycle's pull: no second GET.
    func test_aDeviceThatNeverPulled_andHoldsWhatTheServerHolds_pushesNothing_andReadsOnce() async {
        saveLocal([group("G", "News")])
        let client = server([group("G", "News")], version: 4)
        client.assignmentsToReturn = []
        client.assignmentsVersionToReturn = 1

        await sync(client)

        XCTAssertEqual(client.callOrder, ["getGroups", "getGroupAssignments"])
        XCTAssertEqual(manager.buildGroupsForSync(profileId: localProfileId).map(\.id), ["G"])
    }

    /// A genre folder that could not adopt the server's folder of its name (here, the profile changed
    /// during the sync) is never pushed beside it as a second folder of that name.
    func test_aFoldThatFails_pushesNothing_soTheFolderMadeHereIsNeverASecondFolder() async throws {
        let show = try await follow(urlA, genre: "Technology")
        let starter = try XCTUnwrap(localGroups().first { $0.name == "Technology" })
        UserDefaults.standard.set("another-local-profile", forKey: "activeProfileId")
        let client = server([group("a-tech", "Technology")], version: 4)
        client.replacesOnPush = true

        await sync(client)

        XCTAssertFalse(client.callOrder.contains("syncGroups"), "the folder made here could have gone out beside a-tech")
        XCTAssertEqual(client.groupsToReturn.map(\.id), ["a-tech"])
        XCTAssertEqual(show.groupId, starter.id)
    }

    func test_groupsState_goesWithTheProfile_andRemovingAnotherProfileLeavesIt() async throws {
        try signIn("a@example.com")
        saveLocal([group("G", "News")])
        await sync(server([group("G", "News")], version: 2))
        for key in groupsStateKeys {
            XCTAssertNotNil(UserDefaults.standard.object(forKey: key), "precondition: \(key) was written")
        }

        manager.clearProfileData(profileId: "some-gpodder-profile")
        for key in groupsStateKeys {
            XCTAssertNotNil(UserDefaults.standard.object(forKey: key), "removing another profile leaves \(key)")
        }

        manager.clearProfileData(profileId: localProfileId)
        for key in groupsStateKeys + [ownerKey] {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), "\(key) goes with the profile")
        }
    }
}

// MARK: - A show whose folder was removed keeps a dead id

/// A folder removed by another device leaves its id on the show (`forgetStarterMarkers`), and the assignments step does not
/// always settle it (no base, a base naming another folder, or a failed assignments read). Such a show is ungrouped here:
/// listed so, offered to Organize by Genre, and never pushed under the dead id.
extension GroupsServerIdentitySyncTests {

    func test_aShowLeftWithADeadGroupId_isOfferedToOrganizeByGenre() throws {
        saveLocal([group("H", "Comedy")])
        let show = try subscribe("https://identity-dead.example.com/feed.xml")
        show.categories = ["Technology"]
        show.groupId = "G-removed-elsewhere"
        try context.save()

        XCTAssertEqual(manager.genreOrganizationPreview(), 1, "a show under a folder this profile does not hold is ungrouped")
        XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: localProfileId), 1)
        XCTAssertEqual(localGroups().first { $0.id == show.groupId }?.name, "Technology")
    }

    /// The removal when the assignments read fails. The show keeps the dead id, is listed as ungrouped, and nothing is
    /// pushed under it.
    func test_aFolderRemovedWhileTheAssignmentsReadFails_leavesTheShowUngrouped_andPushesNothing() async throws {
        struct ReadFailed: Error {}
        let show = try subscribe(urlA)
        show.groupId = "G"
        try context.save()
        let first = server([group("G", "News"), group("H", "Comedy", 1)])
        first.assignmentsToReturn = []
        first.assignmentsVersionToReturn = 1
        saveLocal([group("G", "News"), group("H", "Comedy", 1)])
        await sync(first)

        let client = server([group("H", "Comedy", 1)], version: 2)
        client.getGroupAssignmentsError = ReadFailed()
        await sync(client)

        XCTAssertEqual(localGroups().map(\.id), ["H"])
        XCTAssertEqual(show.groupId, "G", "the dead id stays until an assignments read settles it")
        XCTAssertEqual(PodcastGroup.grouping(of: [show], groups: localGroups()).ungrouped.map(\.url), [urlA])
        XCTAssertFalse(client.callOrder.contains("syncGroupAssignments"))
        XCTAssertFalse(client.callOrder.contains("syncGroups"), "nothing is pushed this cycle")
    }
}
