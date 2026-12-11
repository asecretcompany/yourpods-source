// YourPodsTests/EpisodeExportDeliveryTests.swift
import XCTest
@testable import YourPods

/// The Export… route (temporary file and names) and the export settings keys.
final class EpisodeExportDeliveryTests: XCTestCase {

    private var created: [URL] = []

    override func tearDown() {
        for url in created { EpisodeExportDelivery.removeTemporaryFile(url) }
        created = []
        super.tearDown()
    }

    private func makeFile(_ markdown: String = "# Note\n", podcast: String = "Hard Fork", episode: String = "The AI Election") throws -> URL {
        let url = try EpisodeExportDelivery.temporaryFile(markdown: markdown, podcast: podcast, episode: episode)
        created.append(url)
        return url
    }

    // MARK: Temporary file

    // MARK: Launch sweep

    func test_sweepLeftovers_removesOnlyExportTemporaries() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appendingPathComponent("EpisodeExportDeliveryTests-sweep-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }
        try fileManager.createDirectory(at: root.appendingPathComponent("EpisodeExport-A", isDirectory: true), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: root.appendingPathComponent("EpisodeExport-B", isDirectory: true), withIntermediateDirectories: true)
        try Data("# Note\n".utf8).write(to: root.appendingPathComponent("EpisodeExport-B/x.md"))
        try fileManager.createDirectory(at: root.appendingPathComponent("Other/EpisodeExport-Inner", isDirectory: true), withIntermediateDirectories: true)
        try Data("not ours".utf8).write(to: root.appendingPathComponent("EpisodeExportX"))
        try Data("not ours".utf8).write(to: root.appendingPathComponent("My EpisodeExport-notes.txt"))

        let removed = EpisodeExportDelivery.sweepLeftovers(in: root)

        XCTAssertEqual(removed, 2, "the two export directories")
        XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: root.path).sorted(), ["EpisodeExportX", "My EpisodeExport-notes.txt", "Other"],
                       "a lookalike file, a name that only contains the prefix and a nested lookalike are not ours")
        XCTAssertTrue(fileManager.fileExists(atPath: root.appendingPathComponent("Other/EpisodeExport-Inner").path), "only direct children are swept")
    }

    func test_sweepLeftovers_inAMissingDirectory_removesNothing_andDoesNotCrash() {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("EpisodeExportDeliveryTests-missing-\(UUID().uuidString)", isDirectory: true)
        XCTAssertEqual(EpisodeExportDelivery.sweepLeftovers(in: missing), 0)
    }

    func test_temporaryFile_isNamedPodcastDashEpisode_underAPerExportDirectory() throws {
        let url = try makeFile("# The AI Election\n\nBody \u{1F3A7}\n")

        XCTAssertEqual(url.lastPathComponent, "Hard Fork - The AI Election.md")
        let directory = url.deletingLastPathComponent()
        XCTAssertTrue(directory.lastPathComponent.hasPrefix(EpisodeExportDelivery.temporaryDirectoryPrefix))
        XCTAssertEqual(directory.deletingLastPathComponent().resolvingSymlinksInPath().path,
                       FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: url), Data("# The AI Election\n\nBody \u{1F3A7}\n".utf8), "UTF-8, no BOM, bytes as given")
    }

    func test_temporaryFile_twoExportsOfTheSameEpisode_neverShareADirectory() throws {
        let first = try makeFile()
        let second = try makeFile()
        XCTAssertNotEqual(first.deletingLastPathComponent(), second.deletingLastPathComponent())
        XCTAssertEqual(first.lastPathComponent, second.lastPathComponent)
    }

    func test_temporaryFile_names_table() throws {
        let rows: [(podcast: String, episode: String, expected: String)] = [
            ("Hard Fork", "Q&A: What's next?", "Hard Fork - Q&A What's next.md"),
            ("A/B Testing", "Part #1 [Live]", "A B Testing - Part 1 Live.md"),
            ("???", "...", "Untitled podcast - Untitled episode.md"),
            ("", "Only an episode", "Untitled podcast - Only an episode.md"),
            ("  Spaced  Out  ", "x", "Spaced Out - x.md"),
        ]
        for row in rows {
            XCTAssertEqual(try makeFile(podcast: row.podcast, episode: row.episode).lastPathComponent, row.expected,
                           "\(row.podcast) / \(row.episode)")
        }
    }

    func test_temporaryFile_withTitlesLongerThanTheFileSystemAllows_stillWrites() throws {
        // 120 CJK code points are 360 UTF-8 bytes each, and APFS refuses a name over 255 bytes.
        let long = String(repeating: "\u{8A71}", count: 120)
        let url = try makeFile(podcast: long, episode: long)

        XCTAssertLessThanOrEqual(url.lastPathComponent.utf8.count, 255, "the joined name is cut by EpisodeNoteText.exportFileName")
        XCTAssertTrue(url.lastPathComponent.hasSuffix(".md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: Cleanup (Review Focus 5: no temporary file left behind)

    func test_removeTemporaryFile_removesTheFileAndItsDirectory_andIsSafeTwice() throws {
        let url = try makeFile()
        let directory = url.deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        EpisodeExportDelivery.removeTemporaryFile(url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        EpisodeExportDelivery.removeTemporaryFile(url)  // already gone: must not crash or log as an error
    }

    func test_removeTemporaryFile_refusesAnyFileThatIsNotAnExportTemporary() throws {
        let foreign = FileManager.default.temporaryDirectory.appendingPathComponent("NotAnExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: foreign) }
        let file = foreign.appendingPathComponent("keep.md")
        try Data("keep".utf8).write(to: file)

        EpisodeExportDelivery.removeTemporaryFile(file)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "a directory without the export prefix must survive")

        let nested = FileManager.default.temporaryDirectory
            .appendingPathComponent("outer-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(EpisodeExportDelivery.temporaryDirectoryPrefix + "x", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: nested.deletingLastPathComponent()) }
        let nestedFile = nested.appendingPathComponent("keep.md")
        try Data("keep".utf8).write(to: nestedFile)

        EpisodeExportDelivery.removeTemporaryFile(nestedFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedFile.path), "only a direct child of the temporary directory is removed")
    }

    // MARK: Settings keys

    private func makeSettings() throws -> (SettingsManager, UserDefaults, String) {
        let suite = "EpisodeExportDeliveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (SettingsManager(defaults: defaults), defaults, suite)
    }

    func test_settings_uncheckedSections_areSeededWithTranscriptAndTranslations_andPersist() throws {
        let (settings, defaults, suite) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(settings.episodeExportUncheckedSections, ["transcript", "translations"], "both start unticked")
        XCTAssertNil(defaults.object(forKey: "episodeExport.uncheckedSections.v1"), "the seed is a default, not a stored value")

        settings.episodeExportUncheckedSections = ["moments"]
        XCTAssertEqual(SettingsManager(defaults: defaults).episodeExportUncheckedSections, ["moments"], "survives a new instance")
        XCTAssertEqual(defaults.stringArray(forKey: "episodeExport.uncheckedSections.v1"), ["moments"])

        settings.episodeExportUncheckedSections = []
        XCTAssertEqual(settings.episodeExportUncheckedSections, [], "an empty list means everything is ticked, not 'unset'")
    }

    func test_settings_folderBookmarkAndName_roundTrip_andNilRemovesTheKeys() throws {
        let (settings, defaults, suite) = try makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(settings.episodeExportFolderBookmark)
        XCTAssertNil(settings.episodeExportFolderName)

        let bookmark = Data([0x62, 0x6F, 0x6F, 0x6B, 0x00, 0xFF])
        settings.episodeExportFolderBookmark = bookmark
        settings.episodeExportFolderName = "Obsidian Vault"
        let reread = SettingsManager(defaults: defaults)
        XCTAssertEqual(reread.episodeExportFolderBookmark, bookmark)
        XCTAssertEqual(reread.episodeExportFolderName, "Obsidian Vault")
        XCTAssertEqual(defaults.data(forKey: "episodeExport.folderBookmark.v1"), bookmark, "the documented key")
        XCTAssertEqual(defaults.string(forKey: "episodeExport.folderName.v1"), "Obsidian Vault", "the documented key")

        settings.episodeExportFolderBookmark = nil
        settings.episodeExportFolderName = nil
        XCTAssertNil(defaults.object(forKey: "episodeExport.folderBookmark.v1"))
        XCTAssertNil(defaults.object(forKey: "episodeExport.folderName.v1"))
    }
}
