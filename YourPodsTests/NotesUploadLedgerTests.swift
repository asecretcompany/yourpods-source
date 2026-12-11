import XCTest
@testable import YourPods

/// Nextcloud notes sync re-uploaded **every** note on **every** sync cycle, one
/// sequential request each, whether or not anything had changed. It is opt-in and
/// off by default, which is the only reason it has not been the loudest complaint:
/// for a user who turns it on with a few hundred notes it adds a few hundred
/// serial round-trips to every single sync.
///
/// `NotesUploadLedger` records what this device last successfully uploaded, so an
/// unchanged note costs nothing. The ledger is content-addressed rather than
/// time-based: a note edited on another device and pulled back down still uploads,
/// and a clock that jumps cannot suppress a real change.
final class NotesUploadLedgerTests: XCTestCase {

    private let profileId = "test-profile-notes-ledger"
    private var ledgerKey: String { NotesUploadLedger.defaultsKey(profileId: profileId) }

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: ledgerKey)
        UserDefaults.standard.removeObject(forKey: NotesUploadLedger.defaultsKey(profileId: "other-profile"))
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: ledgerKey)
        UserDefaults.standard.removeObject(forKey: NotesUploadLedger.defaultsKey(profileId: "other-profile"))
        super.tearDown()
    }

    func test_needsUpload_isTrue_forANoteTheLedgerHasNeverSeen() {
        let ledger = NotesUploadLedger(profileId: profileId)
        XCTAssertTrue(ledger.needsUpload(id: "ep-1", content: "# Notes"))
    }

    func test_needsUpload_isFalse_onceTheSameContentHasBeenRecorded() {
        var ledger = NotesUploadLedger(profileId: profileId)
        ledger.record(id: "ep-1", content: "# Notes")
        XCTAssertFalse(ledger.needsUpload(id: "ep-1", content: "# Notes"),
                       "an unchanged note must not cost a request")
    }

    func test_needsUpload_isTrue_againWhenTheContentChanges() {
        var ledger = NotesUploadLedger(profileId: profileId)
        ledger.record(id: "ep-1", content: "# Notes")
        XCTAssertTrue(ledger.needsUpload(id: "ep-1", content: "# Notes\n\nOne more thought"),
                      "a content-addressed ledger must notice an edit")
    }

    /// The ledger has to outlive the process or it suppresses nothing — every cold
    /// launch would re-upload the entire note library exactly as before.
    func test_ledger_survivesANewInstance() {
        var first = NotesUploadLedger(profileId: profileId)
        first.record(id: "ep-1", content: "# Notes")
        // Writes are coalesced; both notes services flush via `prune` at the end of
        // every sync path, so this mirrors production rather than reaching past it.
        first.prune(keeping: ["ep-1"])

        let second = NotesUploadLedger(profileId: profileId)
        XCTAssertFalse(second.needsUpload(id: "ep-1", content: "# Notes"))
    }

    func test_ledgers_areScopedPerProfile() {
        var mine = NotesUploadLedger(profileId: profileId)
        mine.record(id: "ep-1", content: "# Notes")

        let theirs = NotesUploadLedger(profileId: "other-profile")
        XCTAssertTrue(theirs.needsUpload(id: "ep-1", content: "# Notes"),
                      "a second server has been told nothing by this device's uploads to the first")
    }

    /// Without pruning the ledger grows forever — and a deleted note whose id is
    /// later reused would be suppressed on the strength of a record about different
    /// content entirely.
    func test_pruning_forgetsNotesThatNoLongerExist() {
        var ledger = NotesUploadLedger(profileId: profileId)
        ledger.record(id: "ep-1", content: "# One")
        ledger.record(id: "ep-2", content: "# Two")

        ledger.prune(keeping: ["ep-1"])

        XCTAssertFalse(ledger.needsUpload(id: "ep-1", content: "# One"))
        XCTAssertTrue(ledger.needsUpload(id: "ep-2", content: "# Two"),
                      "a pruned entry must be forgotten, not merely hidden")
    }

    // MARK: - The services consult it

    /// Stands in for "the same server, account and folder as last time" in the tests
    /// that are only asking about content.
    private static let destination = NextcloudNotesService.destinationFingerprint(
        baseUrl: "https://cloud.example.com", username: "alice", folder: "Notes/YourPods"
    )
    private static let apiDestination = NextcloudNotesAPIService.destinationFingerprint(
        baseUrl: "https://cloud.example.com", username: "alice"
    )

    /// WebDAV flavour. `uploadsNeeded` is the whole decision: `syncToNextcloud` PUTs
    /// exactly what it returns and records each success.
    func test_webDAVUploadsNeeded_skipsUnchangedEpisodes() {
        let notes = [
            makeAnnotation(episodeUrl: "https://example.com/ep-1.mp3", noteText: "First"),
            makeAnnotation(episodeUrl: "https://example.com/ep-2.mp3", noteText: "Second"),
        ]
        var ledger = NotesUploadLedger(profileId: profileId)

        let firstPass = NextcloudNotesService.uploadsNeeded(annotations: notes, ledger: ledger, destination: Self.destination)
        XCTAssertEqual(firstPass.count, 2, "nothing is known yet — both episodes upload")

        for upload in firstPass { ledger.record(id: upload.ledgerId, content: upload.digested) }

        let secondPass = NextcloudNotesService.uploadsNeeded(annotations: notes, ledger: ledger, destination: Self.destination)
        XCTAssertTrue(secondPass.isEmpty,
                      "a second sync cycle with no edits must put nothing on the wire")
    }

    func test_webDAVUploadsNeeded_stillUploadsAnEditedEpisode() {
        let original = [makeAnnotation(episodeUrl: "https://example.com/ep-1.mp3", noteText: "First")]
        var ledger = NotesUploadLedger(profileId: profileId)
        for upload in NextcloudNotesService.uploadsNeeded(annotations: original, ledger: ledger,
                                                          destination: Self.destination) {
            ledger.record(id: upload.ledgerId, content: upload.digested)
        }

        let edited = [makeAnnotation(episodeUrl: "https://example.com/ep-1.mp3", noteText: "First, revised")]
        XCTAssertEqual(NextcloudNotesService.uploadsNeeded(annotations: edited, ledger: ledger,
                                                           destination: Self.destination).count, 1)
    }

    /// Changing the notes folder in Settings points every file at a path the server has
    /// never been asked for. The digest covered only the markdown, so every episode
    /// still looked current, `syncToNextcloud` returned before it ever reached the
    /// directory, and nothing was written to the new folder — the notes simply appeared
    /// to vanish, with the sync reporting success.
    func test_webDAVUploadsNeeded_reUploadsEverything_whenTheFolderChanges() {
        let notes = [
            makeAnnotation(episodeUrl: "https://example.com/ep-1.mp3", noteText: "First"),
            makeAnnotation(episodeUrl: "https://example.com/ep-2.mp3", noteText: "Second"),
        ]
        var ledger = NotesUploadLedger(profileId: profileId)
        for upload in NextcloudNotesService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                          destination: Self.destination) {
            ledger.record(id: upload.ledgerId, content: upload.digested)
        }
        XCTAssertTrue(NextcloudNotesService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                          destination: Self.destination).isEmpty,
                      "precondition: same folder, nothing to do")

        let moved = NextcloudNotesService.destinationFingerprint(
            baseUrl: "https://cloud.example.com", username: "alice", folder: "Notes/Podcasts"
        )
        XCTAssertEqual(NextcloudNotesService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                           destination: moved).count, 2,
                       "a new folder is an empty folder — every note has to be written to it")
    }

    /// Same hazard, one level up: repointing the app at a different Nextcloud.
    func test_notesAPIUploadsNeeded_reUploadsEverything_whenTheServerChanges() {
        let notes = [makeAnnotation(episodeUrl: "https://example.com/ep-1.mp3", noteText: "First")]
        var ledger = NotesUploadLedger(profileId: profileId)
        for upload in NextcloudNotesAPIService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                             destination: Self.apiDestination) {
            ledger.record(id: upload.ledgerId, content: upload.fingerprint)
        }

        let elsewhere = NextcloudNotesAPIService.destinationFingerprint(
            baseUrl: "https://other.example.com", username: "alice"
        )
        XCTAssertEqual(NextcloudNotesAPIService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                              destination: elsewhere).count, 1,
                       "the new server has never seen this note")
    }

    /// Notes API flavour — same contract, different wire format.
    func test_notesAPIUploadsNeeded_skipsUnchangedEpisodes() {
        let notes = [
            makeAnnotation(episodeUrl: "https://example.com/ep-1.mp3", noteText: "First"),
            makeAnnotation(episodeUrl: "https://example.com/ep-2.mp3", noteText: "Second"),
        ]
        var ledger = NotesUploadLedger(profileId: profileId)

        let firstPass = NextcloudNotesAPIService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                               destination: Self.apiDestination)
        XCTAssertEqual(firstPass.count, 2)

        for upload in firstPass { ledger.record(id: upload.ledgerId, content: upload.fingerprint) }

        XCTAssertTrue(NextcloudNotesAPIService.uploadsNeeded(annotations: notes, ledger: ledger,
                                                            destination: Self.apiDestination).isEmpty)
    }

    // MARK: - Helper

    private func makeAnnotation(episodeUrl: String, noteText: String) -> Annotation {
        Annotation(
            episodeUrl: episodeUrl,
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 30,
            noteText: noteText,
            podcastTitle: "Test Podcast",
            episodeTitle: "Test Episode"
        )
    }
}
