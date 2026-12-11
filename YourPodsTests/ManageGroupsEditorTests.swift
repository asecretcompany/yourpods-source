import XCTest
@testable import YourPods

/// Manage Groups edits the saved list, not the copy it loaded when the sheet opened (VIEWA-14): a group a sync merged
/// in while the sheet was open survives the next edit.
final class ManageGroupsEditorTests: XCTestCase {
    func test_edits_keepAGroupASyncMergedInAfterTheSheetOpened() {
        let profile = "manage-groups-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(profile)") }
        let a = PodcastGroup(id: "a", name: "A", sortOrder: 0)
        PodcastGroup.saveGroups([a], forProfileId: profile)
        var editor = ManageGroupsEditor(profileId: profile)
        editor.load()
        PodcastGroup.saveGroups([a, PodcastGroup(id: "b", name: "B", sortOrder: 1)], forProfileId: profile)  // a sync lands

        editor.create(name: "C", icon: "folder.fill")
        XCTAssertEqual(Set(PodcastGroup.loadGroups(forProfileId: profile).map(\.name)), ["A", "B", "C"])
        editor.rename(id: "a", to: "A2", icon: "star.fill")
        XCTAssertEqual(Set(PodcastGroup.loadGroups(forProfileId: profile).map(\.name)), ["A2", "B", "C"])
        let outcome = editor.delete(ids: ["a"])
        XCTAssertFalse(outcome.nowEmpty, "B and C remain, so this is not a deliberate empty")
    }

    /// A drag applies to the saved list by id: the groups keep the shown order and a group a sync added stays.
    func test_move_appliesTheShownDragToTheSavedList() {
        let profile = "manage-groups-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(profile)") }
        let shown = ["A", "B", "C"].enumerated().map { PodcastGroup(id: $1, name: $1, sortOrder: $0) }
        let rows: [(source: IndexSet, destination: Int, expected: [String])] = [
            ([0], 3, ["B", "C", "A", "D"]),     // to the end of what was shown
            ([2], 0, ["C", "A", "B", "D"]),     // to the top
            ([0], 2, ["B", "A", "C", "D"]),     // before C
            ([1], 2, ["A", "B", "C", "D"]),     // onto itself: no change
        ]
        for row in rows {
            PodcastGroup.saveGroups(shown + [PodcastGroup(id: "D", name: "D", sortOrder: 3)], forProfileId: profile)  // a sync added D
            var editor = ManageGroupsEditor(profileId: profile)
            editor.move(from: row.source, to: row.destination, in: shown)
            let saved = PodcastGroup.loadGroups(forProfileId: profile)
            XCTAssertEqual(saved.map(\.id), row.expected, "\(row)")
            XCTAssertEqual(saved.map(\.sortOrder), Array(0..<4))
        }
    }
}
