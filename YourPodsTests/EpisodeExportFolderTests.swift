// YourPodsTests/EpisodeExportFolderTests.swift
import XCTest
@testable import YourPods

/// The Save to Folder write and the bookmark store, in temporary directories.
///
/// Security scope cannot be exercised here: the Simulator grants every path, so `startAccessingSecurityScopedResource()`
/// returns false and the real scoped Mac bookmark is never made. These tests cover the non-scoped bookmark round trip
/// and every branch of the store's logic through a fake; the scoped path is a device and Mac check.
final class EpisodeExportFolderWriterTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("EpisodeExportFolderWriterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        root = nil
        try super.tearDownWithError()
    }

    private func podcastFolder(_ name: String = "Hard Fork") -> URL {
        root.appendingPathComponent("YourPods", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    private func names(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    @discardableResult
    private func write(_ markdown: String = "# Note\n", podcast: String = "Hard Fork", episode: String = "The AI Election") throws -> URL {
        try EpisodeExportFolderWriter.write(markdown: markdown, podcast: podcast, episode: episode, into: root)
    }

    private func assertWriteFailed(_ block: () throws -> Void, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try block(), message, file: file, line: line) { error in
            guard case EpisodeExportError.writeFailed = error else { return XCTFail("expected writeFailed, got \(error)", file: file, line: line) }
        }
    }

    // MARK: Creating folders and the file

    func test_write_createsYourPodsAndPodcastFolders_andWritesTheBytes() throws {
        let markdown = "---\npodcast: \"Hard Fork\"\n---\n\n# The AI Election\n\nCaf\u{00E9} \u{1F3A7}\n"
        let url = try write(markdown)

        XCTAssertEqual(url.lastPathComponent, "The AI Election.md")
        XCTAssertEqual(url.deletingLastPathComponent().resolvingSymlinksInPath().path, podcastFolder().resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: url), Data(markdown.utf8), "exact UTF-8, no BOM, no added bytes")
        XCTAssertEqual(try names(in: root), ["YourPods"])
        XCTAssertEqual(try names(in: root.appendingPathComponent("YourPods")), ["Hard Fork"], "intermediate folders were created")
    }

    func test_write_sanitisesTheNames_andFallsBack() throws {
        XCTAssertEqual(try write(podcast: "A/B: Show?", episode: "Part #1 [Live]").lastPathComponent, "Part 1 Live.md")
        XCTAssertEqual(try names(in: root.appendingPathComponent("YourPods")), ["A B Show"])
        XCTAssertEqual(try write(podcast: "???", episode: "...").lastPathComponent, "Untitled episode.md")
        XCTAssertEqual(try names(in: root.appendingPathComponent("YourPods")), ["A B Show", "Untitled podcast"])
    }

    func test_write_withATitleLongerThanTheFileSystemAllows_stillWrites() throws {
        // 120 CJK code points are 360 UTF-8 bytes. This passes only because `EpisodeNoteText.sanitize` caps a name at 240 bytes.
        let long = String(repeating: "\u{8A71}", count: 120)
        let first = try write(podcast: long, episode: long)
        let second = try write(podcast: long, episode: long)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertLessThanOrEqual(first.lastPathComponent.utf8.count, 255)
        XCTAssertLessThanOrEqual(second.lastPathComponent.utf8.count, 255, "the ' 2' suffix still fits")
        XCTAssertNotEqual(first, second)
    }

    // MARK: Keep both, never overwrite

    func test_write_aSecondExportOfTheSameEpisode_keepsBothNotes() throws {
        let first = try write("first\n")
        let second = try write("second\n")
        let third = try write("third\n")

        XCTAssertEqual([first, second, third].map(\.lastPathComponent), ["The AI Election.md", "The AI Election 2.md", "The AI Election 3.md"])
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first\n")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second\n")
        XCTAssertEqual(try String(contentsOf: third, encoding: .utf8), "third\n")
        XCTAssertEqual(try names(in: podcastFolder()), ["The AI Election 2.md", "The AI Election 3.md", "The AI Election.md"], "no temporary file is left")
    }

    func test_write_aNameThatDiffersOnlyByCase_neverOverwritesTheExistingNote() throws {
        let existing = try write("original bytes\n", episode: "Episode")
        let originalBytes = try Data(contentsOf: existing)

        let lower = try write("lower\n", episode: "episode")
        let upper = try write("upper\n", episode: "EPISODE")

        XCTAssertEqual(lower.lastPathComponent, "episode 2.md", "Episode.md and episode.md are the same name on APFS and iCloud")
        XCTAssertEqual(upper.lastPathComponent, "EPISODE 3.md")
        XCTAssertEqual(try Data(contentsOf: existing), originalBytes, "the first note's bytes are unchanged")
        XCTAssertEqual(try names(in: podcastFolder()).count, 3)
    }

    func test_write_aNameThatDiffersOnlyByUnicodeNormalisation_neverOverwritesTheExistingNote() throws {
        let nfc = "\u{00C9}pisode"          // "É" as one scalar
        let nfd = "E\u{0301}pisode"         // "E" plus a combining acute accent
        XCTAssertNotEqual(Array(nfc.unicodeScalars), Array(nfd.unicodeScalars), "precondition: different scalars")
        XCTAssertEqual(nfc, nfd, "precondition: the same string to Swift, as to APFS")
        let existing = try write("original bytes\n", episode: nfc)
        let originalBytes = try Data(contentsOf: existing)

        let second = try write("second\n", episode: nfd)

        XCTAssertEqual(second.lastPathComponent.precomposedStringWithCanonicalMapping, "\u{00C9}pisode 2.md".precomposedStringWithCanonicalMapping)
        XCTAssertEqual(try Data(contentsOf: existing), originalBytes)
        XCTAssertEqual(try names(in: podcastFolder()).count, 2)
    }

    /// An evicted iCloud file is listed as `.<name>.icloud`, not as `<name>`. Taking the name `<name>` would write a file
    /// the sync then sees as a second version of the evicted one: an iCloud conflict copy.
    func test_write_besideAnEvictedICloudPlaceholder_keepsBothNotes() throws {
        let folder = podcastFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let placeholder = folder.appendingPathComponent(".Ep.md.icloud")
        let placeholderBytes = Data("placeholder plist\n".utf8)
        try placeholderBytes.write(to: placeholder)

        let written = try write("mine\n", episode: "Ep")

        XCTAssertEqual(written.lastPathComponent, "Ep 2.md", "the evicted note's name is taken")
        XCTAssertEqual(try Data(contentsOf: written), Data("mine\n".utf8))
        XCTAssertEqual(try Data(contentsOf: placeholder), placeholderBytes, "the placeholder is untouched")
        XCTAssertEqual(try names(in: folder), [".Ep.md.icloud", "Ep 2.md"], "and no temporary is left behind")
    }

    /// Two exports of one episode at once (two windows, or a double tap): the coordinator serialises the listing, the name
    /// choice and the move, so neither sees the other's name as free. Repeated over fresh episodes, because the race it guards
    /// is a window of microseconds between listing and moving; without the serialisation one writer in a round loses.
    func test_write_twoSimultaneousExportsOfTheSameEpisode_bothSucceed_withDistinctNames() throws {
        final class Outcomes: @unchecked Sendable {
            // Concurrency-safety: the lock guards the array; each writer appends once.
            private let lock = NSLock()
            private var stored: [(bytes: Data, result: Result<URL, any Error>)] = []
            func add(_ bytes: Data, _ result: Result<URL, any Error>) { lock.withLock { stored.append((bytes, result)) } }
            var all: [(bytes: Data, result: Result<URL, any Error>)] { lock.withLock { stored } }
        }
        let root = try XCTUnwrap(self.root)
        for round in 0..<20 {
            let episode = "Round \(round)"
            let outcomes = Outcomes()
            let payloads = [Data("first \(round)\n".utf8), Data("second \(round)\n".utf8)]

            DispatchQueue.concurrentPerform(iterations: 2) { index in
                let result = Result {
                    try EpisodeExportFolderWriter.write(markdown: String(decoding: payloads[index], as: UTF8.self),
                                                        podcast: "Hard Fork", episode: episode, into: root)
                }
                outcomes.add(payloads[index], result)
            }

            let all = outcomes.all
            XCTAssertEqual(all.count, 2, "round \(round)")
            var names: [String] = []
            for outcome in all {
                switch outcome.result {
                case .success(let url):
                    names.append(url.lastPathComponent)
                    XCTAssertEqual(try Data(contentsOf: url), outcome.bytes, "round \(round): each file holds its own writer's bytes")
                case .failure(let error):
                    XCTFail("round \(round): a simultaneous export failed: \(error)")
                }
            }
            XCTAssertEqual(names.sorted(), ["\(episode) 2.md", "\(episode).md"], "round \(round): two distinct names")
        }
        XCTAssertEqual(try names(in: podcastFolder()).count, 40, "20 episodes, two notes each, no temporary left behind")
    }

    func test_write_whenAnotherWriterTakesTheNameFirst_failsWithoutOverwritingOrLeavingATemporary() throws {
        let folder = podcastFolder()
        let rival = Data("rival bytes\n".utf8)

        assertWriteFailed({
            _ = try EpisodeExportFolderWriter.write(markdown: "mine\n", podcast: "Hard Fork", episode: "The AI Election", into: root) { source, destination in
                // Between choosing the name and moving the file, someone else creates the same name.
                try rival.write(to: destination)
                try FileManager.default.moveItem(at: source, to: destination)
            }
        }, "moveItem must refuse an existing destination")

        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("The AI Election.md")), rival, "the other writer's file is intact")
        XCTAssertEqual(try names(in: folder), ["The AI Election.md"], "my temporary file was removed")
    }

    // MARK: Atomic: a failure leaves no partial file

    func test_write_whenTheMoveFails_leavesNoFileAndNoTemporary() throws {
        struct Boom: Error {}
        assertWriteFailed {
            _ = try EpisodeExportFolderWriter.write(markdown: "x\n", podcast: "Hard Fork", episode: "Ep", into: root) { _, _ in throw Boom() }
        }
        XCTAssertEqual(try names(in: podcastFolder()), [], "neither the final name nor the temporary sibling remains")
    }

    func test_write_whenAnExistingNoteIsPresent_andTheMoveFails_theNoteIsUntouched() throws {
        let existing = try write("keep me\n", episode: "Ep")
        struct Boom: Error {}
        assertWriteFailed {
            _ = try EpisodeExportFolderWriter.write(markdown: "x\n", podcast: "Hard Fork", episode: "Ep", into: root) { _, _ in throw Boom() }
        }
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "keep me\n")
        XCTAssertEqual(try names(in: podcastFolder()), ["Ep.md"])
    }

    func test_write_whenYourPodsIsAFile_failsAsWriteFailed() throws {
        try Data("not a folder".utf8).write(to: root.appendingPathComponent("YourPods"))
        assertWriteFailed { _ = try write() }
        XCTAssertEqual(try names(in: root), ["YourPods"])
    }

    func test_writerSource_movesTheFileIntoPlace_andNeverReplacesOne() throws {
        // The default move is `moveItem`, which throws on an existing destination. A race cannot be staged through the
        // default move, so pin the call: swapping it for `replaceItemAt` would silently overwrite.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let path = "YourPods/YourPods/Services/EpisodeExport/EpisodeExportFolderWriter.swift"
        let source = try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
        let code = source.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")

        XCTAssertTrue(code.contains("moveItem(at: source, to: destination)"), "the default move must be FileManager.moveItem")
        XCTAssertFalse(code.contains("replaceItem"), "replaceItemAt overwrites; the note must never be overwritten")
        XCTAssertFalse(code.contains("overwrite"))
    }

    // MARK: Folder unavailable

    func test_write_intoAFolderThatIsGoneOrIsAFile_isFolderUnavailable_andCreatesNothing() throws {
        let gone = root.appendingPathComponent("gone", isDirectory: true)
        let file = root.appendingPathComponent("a-file")
        try Data("x".utf8).write(to: file)

        for folder in [gone, file] {
            XCTAssertThrowsError(try EpisodeExportFolderWriter.write(markdown: "x", podcast: "P", episode: "E", into: folder)) { error in
                guard case EpisodeExportError.folderUnavailable = error else { return XCTFail("expected folderUnavailable, got \(error)") }
            }
        }
        XCTAssertEqual(try names(in: root), ["a-file"], "nothing was created next to the missing folder")
    }
}

/// The URLs a `@Sendable` seam was asked about.
// Concurrency-safety: a test double; the lock guards the array.
private final class LockedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URL] = []
    func append(_ url: URL) { lock.withLock { stored.append(url) } }
    var urls: [URL] { lock.withLock { stored } }
}

final class EpisodeExportFolderStoreTests: XCTestCase {

    private var root: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: SettingsManager!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("EpisodeExportFolderStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "EpisodeExportFolderStoreTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        settings = SettingsManager(defaults: defaults)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        settings = nil
        defaults = nil
        root = nil
        try super.tearDownWithError()
    }

    /// Records every call and answers from a script. Bookmarks here are opaque bytes.
    // Concurrency-safety: a test double driven from one test method on one thread; the lock guards its call logs, and the
    // scripted flags are set before the store under test is used.
    private final class FakeBookmarks: EpisodeExportBookmarking, @unchecked Sendable {
        private let lock = NSLock()
        private var _made: [URL] = []
        private var _resolved: [Data] = []
        var folder: URL
        var isStale = false
        var resolveFails = false
        var makeFails = false
        var fresh = Data("fresh".utf8)

        init(folder: URL) { self.folder = folder }

        var made: [URL] { lock.withLock { _made } }
        var resolved: [Data] { lock.withLock { _resolved } }

        func makeBookmark(for folder: URL) throws -> Data {
            lock.withLock { _made.append(folder) }
            if makeFails { throw CocoaError(.fileReadUnknown) }
            return fresh
        }

        func resolve(_ bookmark: Data) throws -> (url: URL, isStale: Bool) {
            lock.withLock { _resolved.append(bookmark) }
            if resolveFails { throw CocoaError(.fileNoSuchFile) }
            return (folder, isStale)
        }
    }

    private func assertFolderUnavailable(_ block: () throws -> Void, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try block(), message, file: file, line: line) { error in
            guard case EpisodeExportError.folderUnavailable = error else { return XCTFail("expected folderUnavailable, got \(error)", file: file, line: line) }
        }
    }

    // MARK: A real bookmark round trip (non-scoped)

    func test_saveAndResolve_roundTripARealBookmark_onATemporaryFolder() throws {
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: SystemFolderBookmarks(creationOptions: [], resolutionOptions: [.withoutUI]))
        XCTAssertFalse(store.isSet)
        XCTAssertNil(store.displayName)

        try store.save(pickedFolder: root)

        XCTAssertTrue(store.isSet)
        XCTAssertEqual(store.displayName, root.lastPathComponent)
        XCTAssertNotNil(defaults.data(forKey: "episodeExport.folderBookmark.v1"))
        XCTAssertEqual(defaults.string(forKey: "episodeExport.folderName.v1"), root.lastPathComponent)
        let resolved = try store.withFolder { $0 }
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path)
    }

    func test_saveMarkdown_throughARealBookmark_writesAndKeepsBoth() throws {
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: SystemFolderBookmarks(creationOptions: [], resolutionOptions: [.withoutUI]))
        try store.save(pickedFolder: root)

        let first = try store.save(markdown: "one\n", podcast: "Hard Fork", episode: "The AI Election")
        let second = try store.save(markdown: "two\n", podcast: "Hard Fork", episode: "The AI Election")

        XCTAssertEqual(first.lastPathComponent, "The AI Election.md")
        XCTAssertEqual(second.lastPathComponent, "The AI Election 2.md")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one\n")
        XCTAssertEqual(first.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "YourPods")
    }

    func test_withFolder_aBookmarkedFolderThatWasDeleted_isFolderUnavailable_andKeepsTheBookmark() throws {
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: SystemFolderBookmarks(creationOptions: [], resolutionOptions: [.withoutUI]))
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try store.save(pickedFolder: vault)
        try FileManager.default.removeItem(at: vault)

        var ran = false
        assertFolderUnavailable { _ = try store.withFolder { _ in ran = true } }
        XCTAssertFalse(ran, "the body never runs without a folder")
        XCTAssertTrue(store.isSet, "the bookmark stays, so the sheet can say so and offer Choose Folder")
    }

    // MARK: Store logic through the fake

    func test_withFolder_withNothingStored_isFolderUnavailable() {
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: FakeBookmarks(folder: root))
        assertFolderUnavailable { _ = try store.withFolder { $0 } }
    }

    func test_clear_forgetsTheFolder() throws {
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: FakeBookmarks(folder: root))
        try store.save(pickedFolder: root)
        XCTAssertTrue(store.isSet)

        store.clear()

        XCTAssertFalse(store.isSet)
        XCTAssertNil(store.displayName)
        XCTAssertNil(defaults.object(forKey: "episodeExport.folderBookmark.v1"))
        assertFolderUnavailable { _ = try store.withFolder { $0 } }
    }

    func test_save_whenTheSystemRefusesToBookmark_storesNothing() {
        let fake = FakeBookmarks(folder: root)
        fake.makeFails = true
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        assertFolderUnavailable { try store.save(pickedFolder: root) }
        XCTAssertFalse(store.isSet)
        XCTAssertNil(store.displayName)
    }

    func test_withFolder_aStaleBookmarkThatStillResolves_isRefreshedSilently_andTheBodyRuns() throws {
        let fake = FakeBookmarks(folder: root)
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        settings.episodeExportFolderBookmark = Data("stale".utf8)
        fake.isStale = true

        let ran = try store.withFolder { $0 }

        XCTAssertEqual(ran, root)
        XCTAssertEqual(fake.resolved, [Data("stale".utf8)])
        XCTAssertEqual(fake.made, [root], "the bookmark was re-created from the resolved folder")
        XCTAssertEqual(settings.episodeExportFolderBookmark, Data("fresh".utf8), "and stored in place of the stale one")
    }

    func test_withFolder_aFreshBookmark_isLeftAlone() throws {
        let fake = FakeBookmarks(folder: root)
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        settings.episodeExportFolderBookmark = Data("current".utf8)

        _ = try store.withFolder { $0 }

        XCTAssertTrue(fake.made.isEmpty)
        XCTAssertEqual(settings.episodeExportFolderBookmark, Data("current".utf8))
    }

    func test_withFolder_aStaleBookmarkThatCannotBeRefreshed_keepsTheOldOneAndStillRuns() throws {
        let fake = FakeBookmarks(folder: root)
        fake.isStale = true
        fake.makeFails = true
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        settings.episodeExportFolderBookmark = Data("stale".utf8)

        let ran = try store.withFolder { $0 }

        XCTAssertEqual(ran, root)
        XCTAssertEqual(settings.episodeExportFolderBookmark, Data("stale".utf8), "a failed refresh must not discard a bookmark that still works")
    }

    // MARK: Following a renamed folder, and refusing the Trash

    /// A rename usually, but not always, marks the bookmark stale, so the name is read on every resolve.
    func test_withFolder_aFolderRenamedSinceItWasChosen_updatesTheStoredName() throws {
        let renamed = root.appendingPathComponent("Renamed Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: renamed, withIntermediateDirectories: true)
        let fake = FakeBookmarks(folder: renamed)
        XCTAssertFalse(fake.isStale, "precondition: a rename that did not mark the bookmark stale")
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        settings.episodeExportFolderBookmark = Data("ok".utf8)
        settings.episodeExportFolderName = "Old Vault"

        _ = try store.withFolder { $0 }

        XCTAssertEqual(store.displayName, "Renamed Vault", "Settings and the sheet show the folder's current name")
        XCTAssertEqual(settings.episodeExportFolderBookmark, Data("ok".utf8), "the bookmark itself is untouched")
    }

    /// In the sandboxed Mac app `FileManager` resolves the user-domain Trash to the container's own `.Trash`, so the
    /// system relationship test misses `~/.Trash` and `/Volumes/X/.Trashes/<uid>`; the path test is what catches them. Pure, so
    /// it runs here on iOS (the Mac-hosted tests are read-only and may not write files).
    func test_pathIsInTrash_table() {
        let rows: [(path: String, expected: Bool)] = [
            ("/Users/a/.Trash/Vault", true),
            ("/Users/a/.Trash/Vault/YourPods/x.md", true),
            ("/Volumes/X/.Trashes/501/Vault", true),
            ("/Users/a/Documents/Vault", false),
            ("/Users/a/Documents/.Trash-notes/Vault", false),
            ("/Users/a/Trash/Vault", false),
            ("/Users/a/Documents/Vault/.TrashBin", false),
        ]
        for row in rows {
            let url = URL(fileURLWithPath: row.path, isDirectory: true)
            XCTAssertEqual(EpisodeExportFolderStore.pathIsInTrash(url), row.expected, row.path)
        }
    }

    func test_withFolder_aFolderInTheTrash_isFolderUnavailable_keepsTheBookmark_andRunsNoBody() {
        let asked = LockedURLs()
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: FakeBookmarks(folder: root), isInTrash: { url in
            asked.append(url)
            return true
        })
        settings.episodeExportFolderBookmark = Data("ok".utf8)
        settings.episodeExportFolderName = "Vault"

        var ran = false
        assertFolderUnavailable { _ = try store.withFolder { _ in ran = true } }

        XCTAssertFalse(ran, "nothing is written into the Trash: the note would be lost when it is emptied")
        XCTAssertEqual(asked.urls, [root], "the check is asked about the resolved folder")
        XCTAssertEqual(settings.episodeExportFolderBookmark, Data("ok".utf8), "the bookmark stays, so Choose Folder… recovers")
        XCTAssertEqual(store.displayName, "Vault")
    }

    func test_withFolder_anUnresolvableBookmark_isFolderUnavailable_andKeepsTheBookmark() {
        let fake = FakeBookmarks(folder: root)
        fake.resolveFails = true
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        settings.episodeExportFolderBookmark = Data("dead".utf8)

        var ran = false
        assertFolderUnavailable { _ = try store.withFolder { _ in ran = true } }

        XCTAssertFalse(ran)
        XCTAssertEqual(settings.episodeExportFolderBookmark, Data("dead".utf8))
    }

    func test_withFolder_wrapsABodyFailureAsWriteFailed_andPassesExportErrorsThrough() {
        let fake = FakeBookmarks(folder: root)
        let store = EpisodeExportFolderStore(settings: settings, bookmarks: fake)
        settings.episodeExportFolderBookmark = Data("ok".utf8)
        struct Boom: Error {}

        XCTAssertThrowsError(try store.withFolder { _ in throw Boom() }) { error in
            guard case EpisodeExportError.writeFailed(let underlying) = error else { return XCTFail("expected writeFailed, got \(error)") }
            XCTAssertTrue(underlying is Boom)
        }
        assertFolderUnavailable { _ = try store.withFolder { _ in throw EpisodeExportError.folderUnavailable } }
    }
}
