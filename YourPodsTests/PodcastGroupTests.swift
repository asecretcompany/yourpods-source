import XCTest
import SwiftData
@testable import YourPods

/// TDD tests for PodcastGroup model, persistence, and assignment.
final class PodcastGroupTests: XCTestCase {
    
    private let testProfileId = "test-profile-\(UUID().uuidString)"
    
    override func tearDown() {
        super.tearDown()
        // Clean up UserDefaults for test profile
        UserDefaults.standard.removeObject(forKey: "podcastGroups_\(testProfileId)")
    }
    
    private struct GenreFeedFetcher: FeedFetching {
        let podcast: ParsedPodcast
        var beforeReturning: @Sendable () async -> Void = {}

        func fetchFeed(url feedUrl: String, authHeader: String?) async throws
            -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
            await beforeReturning()
            return (podcast, [])
        }
    }

    @MainActor
    private func withGenreLibrary(
        profileId: String? = nil,
        fetcher: GenreFeedFetcher = .init(podcast: .init(title: "Show")),
        _ test: @MainActor (PodcastManager, ModelContext, String) async throws -> Void
    ) async throws {
        let profileId = profileId ?? testProfileId
        let defaults = UserDefaults.standard
        let priorProfile = defaults.object(forKey: "activeProfileId")
        defaults.set(profileId, forKey: "activeProfileId")
        defer {
            defaults.set(priorProfile, forKey: "activeProfileId")
            for id in [profileId, profileId + "-other"] {
                for prefix in ["podcastGroups_", "subscriptionUrls_", "pendingSubscriptionAdds_",
                               "pendingSubscriptionFetches_", "pendingSubscriptionRemovals_", "automaticGroupAssignments_"] {
                    defaults.removeObject(forKey: prefix + id)
                }
            }
        }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let manager = PodcastManager(modelContext: container.mainContext, feedFetcher: fetcher)
        try await test(manager, container.mainContext, profileId)
    }

    @MainActor
    func test_subscribe_reusesTheFirstMatchingFolderInDisplayOrder() async throws {
        let feed = ParsedPodcast(title: "Show", categories: ["   ", "  Technology  ", "Business"],
                                 subcategory: "Podcasting")
        try await withGenreLibrary(fetcher: .init(podcast: feed)) { manager, _, profileId in
            PodcastGroup.saveGroups([
                PodcastGroup(id: "last", name: "Technology", sortOrder: 4),
                PodcastGroup(id: "first", name: " TECHNOLOGY ", sortOrder: 1)
            ], forProfileId: profileId)

            try await manager.addSubscription(url: "https://groups.example/show")

            XCTAssertEqual(manager.subscriptions.first?.groupId, "first")
            XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: profileId).map(\.id), ["first", "last"])
        }
    }

    @MainActor
    func test_concurrentLocalSubscriptions_shareOneNewGenreFolderAtTheEnd() async throws {
        let feed = ParsedPodcast(title: "Show", categories: ["  Science  "])
        try await withGenreLibrary(fetcher: .init(podcast: feed)) { manager, _, profileId in
            PodcastGroup.saveGroups([PodcastGroup(id: "manual", name: "My Shows", sortOrder: 8)],
                                    forProfileId: profileId)

            async let first: Void = manager.addSubscription(url: "https://groups.example/daily")
            async let second: Void = manager.addSubscription(url: "https://groups.example/weekly")
            _ = try await (first, second)

            let groups = PodcastGroup.loadGroups(forProfileId: profileId)
            XCTAssertEqual(groups.map(\.name), ["My Shows", "Science"])
            let genre = try XCTUnwrap(groups.last)
            XCTAssertEqual(genre.sortOrder, 9)
            XCTAssertEqual(genre.iconName, "folder.fill")
            XCTAssertNil(genre.colorHex)
            XCTAssertEqual(manager.subscriptions.compactMap(\.groupId), [genre.id, genre.id])
        }
    }

    @MainActor
    func test_subscribingDuringAProfileSwitch_leavesTheNewProfileAndItsFoldersAlone() async throws {
        let profileId = testProfileId
        let other = profileId + "-other"
        let fetcher = GenreFeedFetcher(podcast: .init(title: "Show", categories: ["News"])) {
            await MainActor.run { UserDefaults.standard.set(other, forKey: "activeProfileId") }
        }
        try await withGenreLibrary(profileId: profileId, fetcher: fetcher) { manager, _, _ in
            do {
                try await manager.addSubscription(url: "https://groups.example/slow")
                XCTFail("A subscription started in another profile should be cancelled")
            } catch is CancellationError {
            }
            XCTAssertTrue(manager.subscriptions.isEmpty)
            XCTAssertTrue(manager.pendingSubscriptionAdds().isEmpty)
            XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: profileId), .notFound)
            XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: other), .notFound)
        }
    }

    @MainActor
    func test_bulkOrganization_rechecksEligibilityAndPreservesStoredAssignments() async throws {
        try await withGenreLibrary { manager, context, profileId in
            let manual = PodcastGroup(id: "manual", name: "My Shows")
            PodcastGroup.saveGroups([manual], forProfileId: profileId)
            let eligible = Podcast(url: "https://groups.example/eligible", title: "Eligible")
            eligible.categories = [" ", " History ", "Science"]
            let movedAfterPreview = Podcast(url: "https://groups.example/moved", title: "Moved")
            movedAfterPreview.categories = ["Science"]
            let shared = Podcast(url: "https://groups.example/shared", title: "Shared")
            shared.categories = ["News"]
            shared.groupId = "another-profile-folder"
            // Another local profile holds that folder (an id no profile holds is a removed folder).
            let otherProfile = "another-profile-\(UUID().uuidString)"
            PodcastGroup.saveGroups([PodcastGroup(id: "another-profile-folder", name: "Theirs")], forProfileId: otherProfile)
            defer { PodcastGroup.removeGroups(forProfileId: otherProfile) }
            let blank = Podcast(url: "https://groups.example/blank", title: "Blank")
            blank.categories = ["", "  "]
            blank.subcategory = "Business"
            for show in [eligible, movedAfterPreview, shared, blank] {
                context.insert(show)
                manager.associateWithCurrentProfile(url: show.url)
            }
            try context.save()
            manager.loadSubscriptions()

            XCTAssertEqual(manager.genreOrganizationPreview(), 2)
            manager.setGroupFromUser(manual.id, for: [movedAfterPreview])

            XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: profileId), 1)
            let groups = PodcastGroup.loadGroups(forProfileId: profileId)
            XCTAssertEqual(groups.map(\.name), ["My Shows", "History"])
            let history = try XCTUnwrap(groups.first { $0.name == "History" })
            XCTAssertEqual(eligible.groupId, history.id)
            XCTAssertEqual(movedAfterPreview.groupId, manual.id)
            XCTAssertEqual(shared.groupId, "another-profile-folder")
            XCTAssertNil(blank.groupId)
            XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: profileId), 0)

            manager.setGroupFromUser(nil, for: [eligible])
            XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: profileId), 1)
            XCTAssertEqual(eligible.groupId, history.id)
            XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: profileId), groups)
        }
    }

    @MainActor
    func test_bulkOrganization_rejectsAStaleProfilePreview() async throws {
        try await withGenreLibrary { manager, context, profileId in
            let show = Podcast(url: "https://groups.example/eligible", title: "Eligible")
            show.categories = ["History"]
            context.insert(show)
            manager.associateWithCurrentProfile(url: show.url)
            try context.save()
            manager.loadSubscriptions()

            XCTAssertEqual(manager.genreOrganizationPreview(), 1)
            let other = profileId + "-other"
            UserDefaults.standard.set(other, forKey: "activeProfileId")

            XCTAssertNil(manager.organizeUngroupedShowsByGenre(forProfile: profileId))
            XCTAssertNil(show.groupId)
            XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: profileId), .notFound)
            XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: other), .notFound)
        }
    }

    @MainActor
    func test_corruptFolders_leaveANewSubscriptionUsableAndRetryable() async throws {
        let feed = ParsedPodcast(title: "Show", categories: ["News"])
        try await withGenreLibrary(fetcher: .init(podcast: feed)) { manager, _, profileId in
            let key = "podcastGroups_\(profileId)"
            UserDefaults.standard.set("not a folder list", forKey: key)

            try await manager.addSubscription(url: "https://groups.example/show")

            let show = try XCTUnwrap(manager.subscriptions.first)
            XCTAssertNil(show.groupId)
            XCTAssertNil(manager.genreOrganizationPreview())
            XCTAssertNil(manager.organizeUngroupedShowsByGenre(forProfile: profileId))
            XCTAssertEqual(UserDefaults.standard.string(forKey: key), "not a folder list")

            UserDefaults.standard.removeObject(forKey: key)
            let savedGuard = SuspensionGuard.shared
            do {
                SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })
                defer { SuspensionGuard.shared = savedGuard }
                XCTAssertNil(manager.organizeUngroupedShowsByGenre(forProfile: profileId))
                XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: profileId), .notFound)
                XCTAssertNil(show.groupId)
            }
            XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: profileId), 1)
            XCTAssertNotNil(show.groupId)
        }
    }

    @MainActor
    func test_addAndFolderlessImportWithoutAProfileLeaveShowsEligibleOnceOwned() async throws {
        let feed = ParsedPodcast(title: "Show", categories: ["News"])
        try await withGenreLibrary(fetcher: .init(podcast: feed)) { manager, context, profileId in
            let defaults = UserDefaults.standard
            let keys = ["podcastGroups_global", "pendingSubscriptionAdds_global", "pendingSubscriptionRemovals_global"]
            let prior = keys.map { defaults.object(forKey: $0) }
            defer { for (key, value) in zip(keys, prior) { defaults.set(value, forKey: key) } }

            let manual = PodcastGroup(id: "existing-global", name: "Keep this folder")
            PodcastGroup.saveGroups([manual], forProfileId: "global")
            defaults.removeObject(forKey: "activeProfileId")
            manager.loadSubscriptions()

            let followedURL = "https://groups.example/follow"
            let importedURL = "https://groups.example/import"
            try await manager.addSubscription(url: followedURL)
            let payload = NewPodcastPayload(url: importedURL, parsed: feed, episodes: [], sortOrder: 1)
            let imported = await manager.addImportedPodcast(payload, credentials: nil, settings: nil, groupName: nil)

            XCTAssertTrue(imported)
            XCTAssertTrue(manager.subscriptions.isEmpty)
            let rows = try context.fetch(FetchDescriptor<Podcast>())
            XCTAssertEqual(Set(rows.map(\.url)), [followedURL, importedURL])
            XCTAssertTrue(rows.allSatisfy { $0.groupId == nil }, "No active profile owns either row yet")
            XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: "global"), [manual])

            defaults.set(profileId, forKey: "activeProfileId")
            manager.loadSubscriptions()
            XCTAssertEqual(manager.genreOrganizationPreview(), 2)
            XCTAssertEqual(manager.organizeUngroupedShowsByGenre(forProfile: profileId), 2)
            XCTAssertEqual(PodcastGroup.loadGroups(forProfileId: profileId).map(\.name), ["News"])
        }
    }

    // MARK: - Model Creation
    
    func test_createGroup_hasExpectedDefaults() {
        let group = PodcastGroup(name: "News")
        
        XCTAssertFalse(group.id.isEmpty, "Group should have a non-empty ID")
        XCTAssertEqual(group.name, "News")
        XCTAssertEqual(group.sortOrder, 0)
        XCTAssertEqual(group.iconName, "folder.fill")
        XCTAssertNil(group.colorHex)
    }
    
    func test_createGroup_withCustomProperties() {
        let group = PodcastGroup(
            name: "Tech",
            sortOrder: 2,
            iconName: "desktopcomputer",
            colorHex: "#FF5733"
        )
        
        XCTAssertEqual(group.name, "Tech")
        XCTAssertEqual(group.sortOrder, 2)
        XCTAssertEqual(group.iconName, "desktopcomputer")
        XCTAssertEqual(group.colorHex, "#FF5733")
    }
    
    // MARK: - Codable Round-Trip
    
    func test_codableRoundTrip_preservesAllFields() throws {
        let original = PodcastGroup(
            name: "Comedy",
            sortOrder: 3,
            iconName: "face.smiling",
            colorHex: "#00FF00"
        )
        
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PodcastGroup.self, from: data)
        
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.name, original.name)
        XCTAssertEqual(decoded.sortOrder, original.sortOrder)
        XCTAssertEqual(decoded.iconName, original.iconName)
        XCTAssertEqual(decoded.colorHex, original.colorHex)
    }
    
    // MARK: - Persistence (Stubs — these MUST fail in Red phase)
    
    func test_saveAndLoadGroups_roundTrip() {
        let groups = [
            PodcastGroup(name: "News", sortOrder: 0),
            PodcastGroup(name: "Tech", sortOrder: 1),
            PodcastGroup(name: "Comedy", sortOrder: 2)
        ]
        
        PodcastGroup.saveGroups(groups, forProfileId: testProfileId)
        let loaded = PodcastGroup.loadGroups(forProfileId: testProfileId)
        
        // STUB returns [] — this MUST fail
        XCTAssertEqual(loaded.count, 3, "Should load 3 saved groups")
        XCTAssertEqual(loaded[0].name, "News")
        XCTAssertEqual(loaded[1].name, "Tech")
        XCTAssertEqual(loaded[2].name, "Comedy")
    }
    
    func test_loadGroups_returnsEmptyForUnknownProfile() {
        let loaded = PodcastGroup.loadGroups(forProfileId: "nonexistent-profile")
        XCTAssertTrue(loaded.isEmpty, "Unknown profile should return empty array")
    }

    // MARK: - loadGroupsChecked: decode failure must be distinguishable from empty

    /// A profile that has never had `saveGroups` called for it — genuinely no
    /// groups, distinct from a blob that exists but won't decode.
    func test_loadGroupsChecked_missingKey_returnsNotFound() {
        let result = PodcastGroup.loadGroupsChecked(forProfileId: "\(testProfileId)-checked-missing")
        XCTAssertEqual(result, .notFound)
    }

    /// A blob is present but is not valid `[PodcastGroup]` JSON — storage damage,
    /// which the OLD `loadGroups` collapsed into the exact same `[]` as "no
    /// groups yet", making a corrupt read indistinguishable from a legitimately
    /// empty account. This is the case the sync path must never push.
    func test_loadGroupsChecked_corruptBlob_returnsCorrupt_notNotFoundAndNotLoadedEmpty() {
        let profileId = "\(testProfileId)-checked-corrupt"
        UserDefaults.standard.set(Data([0x00, 0xFF, 0x13, 0x37]), forKey: "podcastGroups_\(profileId)")
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(profileId)") }

        let result = PodcastGroup.loadGroupsChecked(forProfileId: profileId)
        XCTAssertEqual(result, .corrupt)
        XCTAssertNotEqual(result, .notFound, "Corrupt storage must not read the same as an unwritten key")
        XCTAssertNotEqual(result, .loaded([]), "Corrupt storage must not read the same as a confirmed-empty list")
    }

    func test_loadGroupsChecked_validBlob_returnsLoadedWithGroups() {
        let groups = [PodcastGroup(name: "News", sortOrder: 0)]
        PodcastGroup.saveGroups(groups, forProfileId: testProfileId)

        XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: testProfileId), .loaded(groups))
    }

    /// The compatibility wrapper is allowed to collapse notFound/corrupt to `[]` —
    /// every read-only UI call site depends on that — but ONLY the sync path may
    /// ever see the distinction, via `loadGroupsChecked` directly.
    func test_loadGroups_compatWrapper_stillReturnsEmptyArray_onCorruptBlob() {
        let profileId = "\(testProfileId)-compat-corrupt"
        UserDefaults.standard.set(Data([0x01, 0x02]), forKey: "podcastGroups_\(profileId)")
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(profileId)") }

        XCTAssertTrue(PodcastGroup.loadGroups(forProfileId: profileId).isEmpty,
                      "Read-only callers must keep seeing [] for a corrupt blob, same as they always have")
    }


    func test_deleteGroup_removesFromList() {
        let group1 = PodcastGroup(name: "News", sortOrder: 0)
        let group2 = PodcastGroup(name: "Tech", sortOrder: 1)
        let groups = [group1, group2]
        
        PodcastGroup.saveGroups(groups, forProfileId: testProfileId)
        let updated = PodcastGroup.deleteGroup(id: group1.id, from: groups, forProfileId: testProfileId)
        
        // STUB returns input unchanged — this MUST fail
        XCTAssertEqual(updated.count, 1, "Should have 1 group after deletion")
        XCTAssertEqual(updated[0].name, "Tech")
    }
    
    // MARK: - Podcast Assignment
    
    func test_podcastGroupId_defaultsToNil() {
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        XCTAssertNil(podcast.groupId, "New podcast should have nil groupId (ungrouped)")
    }
    
    func test_podcastGroupId_canBeAssigned() {
        let group = PodcastGroup(name: "Tech")
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        
        podcast.groupId = group.id
        
        XCTAssertEqual(podcast.groupId, group.id)
    }
    
    func test_podcastGroupId_canBeCleared() {
        let group = PodcastGroup(name: "Tech")
        let podcast = Podcast(url: "https://example.com/feed", title: "Test Pod")
        
        podcast.groupId = group.id
        XCTAssertNotNil(podcast.groupId)
        
        podcast.groupId = nil
        XCTAssertNil(podcast.groupId, "Clearing groupId should make podcast ungrouped")
    }
    
    // MARK: - Grouping Logic
    
    /// The grouping the Library, CarPlay's Podcasts tab and the OPML export share. It used to be a test-local copy of the
    /// old `groupId!` grouping, which exercised no production code.
    func test_groupPodcastsByGroupId() {
        let group1 = PodcastGroup(name: "News", sortOrder: 0)
        let group2 = PodcastGroup(name: "Tech", sortOrder: 1)
        
        let pod1 = Podcast(url: "https://news1.com/feed", title: "News 1")
        pod1.groupId = group1.id
        let pod2 = Podcast(url: "https://news2.com/feed", title: "News 2")
        pod2.groupId = group1.id
        let pod3 = Podcast(url: "https://tech1.com/feed", title: "Tech 1")
        pod3.groupId = group2.id
        let pod4 = Podcast(url: "https://misc.com/feed", title: "Ungrouped")
        // pod4.groupId stays nil
        
        let result = PodcastGroup.grouping(of: [pod1, pod2, pod3, pod4], groups: [group1, group2])
        
        XCTAssertEqual(result.byGroup[group1.id]?.map(\.title), ["News 1", "News 2"], "News group keeps its two podcasts, in order")
        XCTAssertEqual(result.byGroup[group2.id]?.map(\.title), ["Tech 1"])
        XCTAssertEqual(result.ungrouped.map(\.title), ["Ungrouped"])
    }

    // MARK: - A folder this profile does not hold
    //
    // `Podcast.groupId` lives on the row every profile shares, and the folders live per profile. A show filed under profile A's
    // folder reads, in profile B, as a group B does not have: it must land under Ungrouped, not vanish from the Library, from
    // CarPlay's Podcasts tab and from the OPML export. Display and export only: the stored id is never touched.

    func test_effectiveGroupId_table() {
        let held = PodcastGroup(name: "Held").id
        let rows: [(name: String, stored: String?, known: Set<String>, expected: String?)] = [
            ("a held id", held, [held], held),
            ("a foreign id", "another-profiles-folder", [held], nil),
            ("no id", nil, [held], nil),
            ("a foreign id when this profile has no folders", "another-profiles-folder", [], nil),
            ("no id when this profile has no folders", nil, [], nil),
        ]
        for row in rows {
            XCTAssertEqual(PodcastGroup.effectiveGroupId(row.stored, knownGroupIds: row.known), row.expected, row.name)
        }
    }

    func test_grouping_aShowFiledUnderAnotherProfilesFolder_isUngrouped_andKeepsItsStoredId() {
        let held = PodcastGroup(name: "Mine", sortOrder: 0)
        let inHeld = Podcast(url: "https://a.com/feed", title: "Held")
        inHeld.groupId = held.id
        let foreign = Podcast(url: "https://b.com/feed", title: "Foreign")
        foreign.groupId = "another-profiles-folder"
        let bare = Podcast(url: "https://c.com/feed", title: "Bare")

        let result = PodcastGroup.grouping(of: [inHeld, foreign, bare], groups: [held])

        XCTAssertEqual(result.byGroup[held.id]?.map(\.title), ["Held"])
        XCTAssertNil(result.byGroup["another-profiles-folder"], "a folder this profile does not hold gets no section")
        XCTAssertEqual(result.ungrouped.map(\.title), ["Foreign", "Bare"], "the foreign-id show is listed, under Ungrouped")
        XCTAssertEqual(foreign.groupId, "another-profiles-folder", "display only: the stored id is the other profile's, and stays")
    }

    func test_grouping_withNoFolders_listsEveryShowUngrouped() {
        let foreign = Podcast(url: "https://b.com/feed", title: "Foreign")
        foreign.groupId = "another-profiles-folder"
        let bare = Podcast(url: "https://c.com/feed", title: "Bare")

        let result = PodcastGroup.grouping(of: [foreign, bare], groups: [])

        XCTAssertTrue(result.byGroup.isEmpty)
        XCTAssertEqual(result.ungrouped.map(\.title), ["Foreign", "Bare"])
    }
    
    // MARK: - OPML Group Export/Import
    
    func test_opmlExport_withGroups_producesNestedOutlines() {
        let group = PodcastGroup(name: "News")
        let pod1 = Podcast(url: "https://news.com/feed", title: "The Daily")
        pod1.groupId = group.id
        let pod2 = Podcast(url: "https://misc.com/feed", title: "Serial")
        // pod2 stays ungrouped
        
        let xml = OPMLService.export(podcasts: [pod1, pod2], groups: [group])
        
        // Should contain a nested outline for the group
        XCTAssertTrue(xml.contains("<outline text=\"News\" title=\"News\">"), "Should have group outline element")
        // The grouped podcast should be inside the group
        XCTAssertTrue(xml.contains("xmlUrl=\"https://news.com/feed\""), "Should contain grouped podcast URL")
        // Ungrouped podcast should be at top level
        XCTAssertTrue(xml.contains("xmlUrl=\"https://misc.com/feed\""), "Should contain ungrouped podcast URL")
    }
    
    /// The export is a backup people use: a show filed under a folder this profile does not hold must be in it, at the top
    /// level, not silently left out.
    func test_opmlExport_aShowFiledUnderAnotherProfilesFolder_isExported_withoutAFolder() {
        let group = PodcastGroup(name: "News")
        let held = Podcast(url: "https://news.com/feed", title: "The Daily")
        held.groupId = group.id
        let foreign = Podcast(url: "https://foreign.com/feed", title: "Foreign Show")
        foreign.groupId = "another-profiles-folder"

        let xml = OPMLService.export(podcasts: [held, foreign], groups: [group])

        XCTAssertTrue(xml.contains("xmlUrl=\"https://foreign.com/feed\""), "the foreign-id show is exported")
        let parsed = OPMLService.parseWithGroups(from: Data(xml.utf8))
        XCTAssertEqual(parsed.groupedUrls["News"], ["https://news.com/feed"], "only the held show is inside the folder")
        XCTAssertEqual(parsed.ungroupedUrls, ["https://foreign.com/feed"], "the foreign-id show is at the top level, with no folder")
        XCTAssertEqual(foreign.groupId, "another-profiles-folder", "the export does not touch the stored id")
    }

    func test_opmlImport_withNestedOutlines_parsesGroups() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="News" title="News">
              <outline type="rss" text="The Daily" xmlUrl="https://news.com/feed"/>
            </outline>
            <outline type="rss" text="Serial" xmlUrl="https://misc.com/feed"/>
          </body>
        </opml>
        """
        let data = opml.data(using: .utf8)!
        
        let result = OPMLService.parseWithGroups(from: data)
        
        XCTAssertEqual(result.groups.count, 1, "Should parse 1 group")
        XCTAssertEqual(result.groups.first?.name, "News")
        XCTAssertEqual(result.groupedUrls[result.groups.first?.name ?? ""]?.count, 1, "News group should have 1 URL")
        XCTAssertEqual(result.ungroupedUrls.count, 1, "Should have 1 ungrouped URL")
        XCTAssertEqual(result.ungroupedUrls.first, "https://misc.com/feed")
    }
    
    // MARK: - OPML Group Import: multiple feeds per group
    //
    // These drive the real `OPMLService.parseWithGroups` and assert on the real
    // parsed buckets. Each asserts BOTH that a feed lands in its group AND that
    // it is absent from `ungroupedUrls` — the defect they pin did not drop feeds,
    // it silently relocated them to the ungrouped bucket, so a presence-only
    // assertion on `groupedUrls` would not have distinguished the two.

    func test_opmlImport_groupWithThreeFeeds_keepsAllThreeInTheGroup() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="News" title="News">
              <outline type="rss" text="First" xmlUrl="https://news.com/one"/>
              <outline type="rss" text="Second" xmlUrl="https://news.com/two"/>
              <outline type="rss" text="Third" xmlUrl="https://news.com/three"/>
            </outline>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        XCTAssertEqual(result.groups.map(\.name), ["News"], "Should parse exactly one group")
        XCTAssertEqual(
            result.groupedUrls["News"],
            ["https://news.com/one", "https://news.com/two", "https://news.com/three"],
            "All three feeds should stay in News, in document order"
        )
        XCTAssertEqual(
            result.ungroupedUrls, [],
            "No feed inside a group may leak into the ungrouped bucket (got \(result.ungroupedUrls))"
        )
    }

    func test_opmlImport_twoGroupsWithThreeFeedsEach_keepsEveryFeedInItsOwnGroup() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="News" title="News">
              <outline type="rss" text="N1" xmlUrl="https://news.com/one"/>
              <outline type="rss" text="N2" xmlUrl="https://news.com/two"/>
              <outline type="rss" text="N3" xmlUrl="https://news.com/three"/>
            </outline>
            <outline text="Tech" title="Tech">
              <outline type="rss" text="T1" xmlUrl="https://tech.com/one"/>
              <outline type="rss" text="T2" xmlUrl="https://tech.com/two"/>
              <outline type="rss" text="T3" xmlUrl="https://tech.com/three"/>
            </outline>
            <outline type="rss" text="Loose" xmlUrl="https://misc.com/feed"/>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        XCTAssertEqual(result.groups.map(\.name), ["News", "Tech"], "Should parse both groups, in document order")
        XCTAssertEqual(result.groups.map(\.sortOrder), [0, 1], "Group sort order should follow document order")
        XCTAssertEqual(
            result.groupedUrls["News"],
            ["https://news.com/one", "https://news.com/two", "https://news.com/three"]
        )
        XCTAssertEqual(
            result.groupedUrls["Tech"],
            ["https://tech.com/one", "https://tech.com/two", "https://tech.com/three"]
        )
        // Absence: only the genuinely top-level feed is ungrouped.
        XCTAssertEqual(
            result.ungroupedUrls, ["https://misc.com/feed"],
            "Only the top-level feed belongs in the ungrouped bucket (got \(result.ungroupedUrls))"
        )
    }

    /// EDGE: a nested folder takes ownership of its own feeds, and the OUTER group's
    /// context must be restored when the nested folder closes — the feed after the
    /// nested folder still belongs to the outer group.
    func test_opmlImport_nestedGroup_restoresOuterGroupAfterItCloses() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="News" title="News">
              <outline type="rss" text="Before" xmlUrl="https://news.com/before"/>
              <outline text="Politics" title="Politics">
                <outline type="rss" text="Inner" xmlUrl="https://news.com/politics"/>
              </outline>
              <outline type="rss" text="After" xmlUrl="https://news.com/after"/>
            </outline>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        XCTAssertEqual(result.groups.map(\.name), ["News", "Politics"])
        XCTAssertEqual(
            result.groupedUrls["News"],
            ["https://news.com/before", "https://news.com/after"],
            "Feeds on either side of a nested folder belong to the outer group"
        )
        XCTAssertEqual(
            result.groupedUrls["Politics"],
            ["https://news.com/politics"],
            "The innermost enclosing folder owns its feed"
        )
        XCTAssertEqual(result.ungroupedUrls, [], "Nothing here is ungrouped (got \(result.ungroupedUrls))")
    }

    /// EDGE: a self-closing outline that is neither a feed nor a folder body
    /// (a label/separator some exporters emit) must not capture the feeds that
    /// follow it.
    func test_opmlImport_selfClosingLabelOutline_doesNotCaptureFollowingFeeds() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="Separator"/>
            <outline type="rss" text="Loose" xmlUrl="https://misc.com/feed"/>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        XCTAssertEqual(
            result.ungroupedUrls, ["https://misc.com/feed"],
            "A feed following an empty self-closing outline is still ungrouped (got \(result.ungroupedUrls))"
        )
        XCTAssertEqual(
            result.groupedUrls["Separator"] ?? [], [],
            "An empty self-closing outline must not swallow the next sibling feed"
        )
    }

    /// EDGE: a feed outline whose `xmlUrl` is present but empty is unusable. It must
    /// be skipped as a feed and must NOT be mistaken for a folder, which would both
    /// invent a bogus group and capture every feed that follows it.
    func test_opmlImport_feedWithEmptyXmlUrl_isSkippedAndNotTreatedAsAGroup() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline type="rss" text="Broken Show" xmlUrl=""/>
            <outline type="rss" text="Good Show" xmlUrl="https://good.com/feed"/>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        XCTAssertEqual(
            result.groups.map(\.name), [],
            "A feed with an empty xmlUrl is not a folder (got \(result.groups.map(\.name)))"
        )
        XCTAssertEqual(
            result.ungroupedUrls, ["https://good.com/feed"],
            "The usable feed imports ungrouped; the broken one is dropped (got \(result.ungroupedUrls))"
        )
        XCTAssertEqual(result.groupedUrls, [:], "Nothing should be grouped here")
    }

    // MARK: - OPML Import: folder identity
    //
    // Two behaviours the parser relies on that nothing else pins down: two folders
    // sharing a name collapse to ONE group (asserted on group *cardinality*, since
    // `groupedUrls` is keyed by name and merges either way — the count is the only
    // observable that distinguishes merging from duplicating), and a folder may be
    // named by `text` OR by `title`, so neither attribute alone may be relied on.

    func test_opmlImport_twoFoldersSharingAName_mergeIntoOneGroup() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="News" title="News">
              <outline type="rss" text="N1" xmlUrl="https://news.com/one"/>
            </outline>
            <outline text="Tech" title="Tech">
              <outline type="rss" text="T1" xmlUrl="https://tech.com/one"/>
            </outline>
            <outline text="News" title="News">
              <outline type="rss" text="N2" xmlUrl="https://news.com/two"/>
            </outline>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        // Cardinality is the assertion that distinguishes a merge from a duplicate:
        // `groupedUrls` collapses by name whether or not the group list does.
        XCTAssertEqual(
            result.groups.map(\.name), ["News", "Tech"],
            "A repeated folder name must not create a second group (got \(result.groups.map(\.name)))"
        )
        XCTAssertEqual(
            result.groups.map(\.sortOrder), [0, 1],
            "Sort order must not skip a number for the merged folder"
        )
        XCTAssertEqual(
            result.groupedUrls["News"],
            ["https://news.com/one", "https://news.com/two"],
            "Both folders' feeds belong to the one News group, in document order"
        )
        XCTAssertEqual(result.groupedUrls["Tech"], ["https://tech.com/one"])
        XCTAssertEqual(
            result.ungroupedUrls, [],
            "A feed inside the repeated folder must not fall out to ungrouped (got \(result.ungroupedUrls))"
        )

        // The merged group must survive into the subscribe plan with a real group id
        // behind it — a bucket naming a group that does not exist is the orphan case.
        let plan = result.orderedImportPlan()
        XCTAssertEqual(
            plan.urls,
            ["https://news.com/one", "https://news.com/two", "https://tech.com/one"],
            "Merged folder's feeds stay together at the first folder's position"
        )
        XCTAssertEqual(plan.groupForUrl["https://news.com/two"], "News")
    }

    /// EDGE: OPML folders in the wild carry `text`, `title`, or both. Neither
    /// attribute on its own may be the one the parser reads.
    func test_opmlImport_folderNamedByTextOrTitleAlone_isStillRecognised() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="TextOnly">
              <outline type="rss" text="A" xmlUrl="https://a.com/feed"/>
            </outline>
            <outline title="TitleOnly">
              <outline type="rss" text="B" xmlUrl="https://b.com/feed"/>
            </outline>
          </body>
        </opml>
        """

        let result = OPMLService.parseWithGroups(from: Data(opml.utf8))

        XCTAssertEqual(
            result.groups.map(\.name), ["TextOnly", "TitleOnly"],
            "A folder carrying only text, and one carrying only title, are both folders (got \(result.groups.map(\.name)))"
        )
        XCTAssertEqual(result.groupedUrls["TextOnly"], ["https://a.com/feed"])
        XCTAssertEqual(result.groupedUrls["TitleOnly"], ["https://b.com/feed"])
        XCTAssertEqual(
            result.ungroupedUrls, [],
            "Neither folder may be missed, which would drop its feed to top level (got \(result.ungroupedUrls))"
        )
    }

    // MARK: - OPML Import Ordering
    //
    // `groupedUrls` is a Dictionary. Import subscribes sequentially in the order it
    // is handed, so reading that dictionary directly makes the resulting library
    // order depend on Swift's per-process hash seed. `orderedImportPlan()` pins it
    // to document order. Three groups are used deliberately: a dictionary walk
    // agrees with document order only by luck, and with three keys that luck is 1/6.

    func test_orderedImportPlan_subscribesInDocumentOrder_groupsThenUngrouped() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Test</title></head>
          <body>
            <outline text="Alpha" title="Alpha">
              <outline type="rss" text="A1" xmlUrl="https://a.com/1"/>
              <outline type="rss" text="A2" xmlUrl="https://a.com/2"/>
            </outline>
            <outline text="Beta" title="Beta">
              <outline type="rss" text="B1" xmlUrl="https://b.com/1"/>
              <outline type="rss" text="B2" xmlUrl="https://b.com/2"/>
            </outline>
            <outline text="Gamma" title="Gamma">
              <outline type="rss" text="G1" xmlUrl="https://g.com/1"/>
              <outline type="rss" text="G2" xmlUrl="https://g.com/2"/>
            </outline>
            <outline type="rss" text="Loose" xmlUrl="https://misc.com/feed"/>
          </body>
        </opml>
        """

        let plan = OPMLService.parseWithGroups(from: Data(opml.utf8)).orderedImportPlan()

        XCTAssertEqual(
            plan.urls,
            [
                "https://a.com/1", "https://a.com/2",
                "https://b.com/1", "https://b.com/2",
                "https://g.com/1", "https://g.com/2",
                "https://misc.com/feed"
            ],
            "Feeds subscribe in document order — groups in file order, ungrouped last"
        )
        XCTAssertEqual(
            plan.groupForUrl,
            [
                "https://a.com/1": "Alpha", "https://a.com/2": "Alpha",
                "https://b.com/1": "Beta", "https://b.com/2": "Beta",
                "https://g.com/1": "Gamma", "https://g.com/2": "Gamma"
            ],
            "Every grouped feed carries its folder; the ungrouped feed carries none"
        )
        XCTAssertNil(
            plan.groupForUrl["https://misc.com/feed"],
            "A top-level feed must not be assigned to any group"
        )
    }

    /// EDGE: a grouped bucket whose folder has no entry in `groups` must still be
    /// subscribed — ungrouped — rather than silently vanishing from the import.
    func test_orderedImportPlan_orphanedGroupBucket_stillSubscribesItsFeedsUngrouped() {
        let result = OPMLImportResult(
            groups: [],
            groupedUrls: ["Ghost": ["https://ghost.com/feed"]],
            ungroupedUrls: ["https://misc.com/feed"],
            podcastSettings: [:]
        )

        let plan = result.orderedImportPlan()

        XCTAssertEqual(
            plan.urls, ["https://ghost.com/feed", "https://misc.com/feed"],
            "An orphaned bucket's feeds are still imported (got \(plan.urls))"
        )
        XCTAssertNil(
            plan.groupForUrl["https://ghost.com/feed"],
            "There is no group to assign it to, so it must carry no group"
        )
    }

    // MARK: - OPML Enrichment (yourpods: namespace)
    
    func test_opmlExport_includesListeningProfileAttributes() {
        let pod = Podcast(url: "https://example.com/feed", title: "Test Pod")
        pod.settings = PodcastSettings()
        pod.settings?.playbackSpeed = 1.5
        pod.settings?.skipIntroSeconds = 30
        pod.settings?.skipOutroSeconds = 15
        pod.settings?.autoQueueMode = .priority
        pod.settings?.autoDownloadNewEpisodes = true
        
        let xml = OPMLService.export(podcasts: [pod], groups: [])
        
        XCTAssertTrue(xml.contains("yourpods:playbackSpeed=\"1.5\""), "Should include playback speed")
        XCTAssertTrue(xml.contains("yourpods:skipIntro=\"30\""), "Should include skip intro")
        XCTAssertTrue(xml.contains("yourpods:skipOutro=\"15\""), "Should include skip outro")
        XCTAssertTrue(xml.contains("yourpods:autoQueueMode=\"priority\""), "Should include auto queue mode")
        XCTAssertTrue(xml.contains("yourpods:autoDownload=\"true\""), "Should include auto download")
    }
    
    func test_opmlImport_parsesYourPodsAttributes() {
        let opml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0" xmlns:yourpods="https://yourpods.app/opml">
          <head><title>Test</title></head>
          <body>
            <outline type="rss" text="Test Pod" xmlUrl="https://example.com/feed"
              yourpods:playbackSpeed="1.5"
              yourpods:skipIntro="30"
              yourpods:skipOutro="15"
              yourpods:autoQueueMode="priority"
              yourpods:autoDownload="true"
            />
          </body>
        </opml>
        """
        let data = opml.data(using: .utf8)!
        
        let result = OPMLService.parseWithGroups(from: data)
        let settings = result.podcastSettings["https://example.com/feed"]
        
        XCTAssertNotNil(settings, "Should have parsed settings for the podcast")
        XCTAssertEqual(settings?.playbackSpeed, 1.5)
        XCTAssertEqual(settings?.skipIntroSeconds, 30)
        XCTAssertEqual(settings?.skipOutroSeconds, 15)
        XCTAssertEqual(settings?.autoQueueMode, .priority)
        XCTAssertEqual(settings?.autoDownloadNewEpisodes, true)
    }

    // MARK: - "Lowest id" among groups of one name

    /// Ids compared ASCII-lowercased in byte order; a tie after lowercasing is broken by plain byte order. iOS mints uppercase
    /// UUIDs and the web lowercase ones, so plain `String <` (uppercase before lowercase) would pick a different winner than
    /// the server and the web.
    func test_serverIdPrecedes_comparesAsciiLowercasedBytes_thenPlainBytes() {
        let rows: [(lhs: String, rhs: String, precedes: Bool)] = [
            ("a-tech", "b-tech", true),
            ("b-tech", "a-tech", false),
            // The two orders disagree here: plain byte order puts "B" (0x42) before "a" (0x61).
            ("B3F1C2D4-0000-4000-8000-000000000001", "a9e8d7c6-0000-4000-8000-000000000002", false),
            ("a9e8d7c6-0000-4000-8000-000000000002", "B3F1C2D4-0000-4000-8000-000000000001", true),
            ("9ABC", "abc0", true),            // digits before letters, in either case
            // A tie after lowercasing: plain byte order, uppercase first.
            ("A1", "a1", true),
            ("a1", "A1", false),
            ("ABCDEF12-3456", "abcdef12-3456", true),
            ("same", "same", false),
            ("abc", "abcd", true),             // a prefix first
            // Only ASCII is folded: "É" (0xC3 0x89) is not lowercased to "é" (0xC3 0xA9).
            ("\u{00C9}", "\u{00E9}", true),
        ]
        for row in rows {
            XCTAssertEqual(PodcastGroup.serverIdPrecedes(row.lhs, row.rhs), row.precedes, "\(row.lhs) < \(row.rhs)")
        }
        let twins = ["b3f1c2d4-web", "B3F1C2D4-IOS", "A0000000-IOS", "a0000000-web"]
        XCTAssertEqual(twins.min(by: PodcastGroup.serverIdPrecedes), "A0000000-IOS")
    }
}
