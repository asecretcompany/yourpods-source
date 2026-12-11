import XCTest
@testable import YourPods

// MARK: - Notes screen: one read per render (views-other-12)

final class NotesViewSnapshotTests: XCTestCase {
    private func note(_ episode: String, at seconds: Double, tags: [String] = [], updated: TimeInterval = 0) -> Annotation {
        let annotation = Annotation(episodeUrl: "https://e.example/\(episode).mp3", podcastUrl: "https://e.example/feed",
                                    timestampSec: seconds, noteText: "n\(seconds)", tags: tags,
                                    podcastTitle: "Pod", episodeTitle: "Episode \(episode)")
        annotation.updatedAt = Date(timeIntervalSince1970: updated)
        return annotation
    }

    /// The screen's body read the notes about eight times per render (tags twice, the empty check, the groups
    /// and four toolbar items), each a sorted fetch that materialised every note on the main context.
    func test_oneRead_feedsTheTagsTheFilterAndTheGroups() {
        let all = [note("a", at: 30, tags: ["idea"], updated: 10), note("b", at: 5, tags: ["idea", "todo"], updated: 20),
                   note("a", at: 10, tags: [], updated: 5)]
        for tag in [nil, "idea", "todo", "missing"] as [String?] {
            var reads = 0
            let snapshot = NotesViewSnapshot.make(selectedTag: tag) { reads += 1; return all }
            XCTAssertEqual(reads, 1, "tag \(tag ?? "none")")
            XCTAssertEqual(snapshot.tags, ["idea", "todo"], "tags come from every note, not the filtered ones")
            XCTAssertEqual(snapshot.annotations.count, tag == nil ? 3 : tag == "idea" ? 2 : tag == "todo" ? 1 : 0)
        }
    }

    func test_groups_areByEpisode_newestEditFirst_andNotesByTimestamp() {
        let all = [note("a", at: 30, updated: 10), note("b", at: 5, updated: 20), note("a", at: 10, updated: 5)]
        let snapshot = NotesViewSnapshot.make(selectedTag: nil) { all }
        XCTAssertEqual(snapshot.groups.map(\.episodeUrl), ["https://e.example/b.mp3", "https://e.example/a.mp3"])
        XCTAssertEqual(snapshot.groups.last?.annotations.map(\.timestampSec), [10, 30])
        XCTAssertEqual(snapshot.groups.last?.episodeTitle, "Episode a")
    }
}

/// Tests for `NotesExportService` — Markdown format, Obsidian URI, and time formatting.
final class NotesExportServiceTests: XCTestCase {

    // MARK: - Markdown Export

    func test_exportAsMarkdown_emptyAnnotations_returnsEmpty() {
        let result = NotesExportService.exportAsMarkdown(annotations: [])
        XCTAssertEqual(result, "")
    }

    func test_exportAsMarkdown_includesYAMLFrontmatter() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 125.5,
                noteText: "Great point",
                tags: ["idea", "research"],
                podcastTitle: "Test Pod",
                episodeTitle: "Episode 1",
                durationSec: 3600
            )
        ]

        let md = NotesExportService.exportAsMarkdown(annotations: annotations)

        XCTAssertTrue(md.contains("---\n"), "Should have YAML frontmatter delimiters")
        XCTAssertTrue(md.contains("podcast: \"Test Pod\""))
        XCTAssertTrue(md.contains("episode: \"Episode 1\""))
        XCTAssertTrue(md.contains("duration: \"1:00:00\""))
        XCTAssertTrue(md.contains("feed: \"https://example.com/feed.xml\""))
        XCTAssertTrue(md.contains("audio: \"https://example.com/ep.mp3\""))
        XCTAssertTrue(md.contains("tags: [\"idea\", \"research\"]"))
    }

    func test_exportAsMarkdown_includesTimestampAndNote() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 125.5,
                noteText: "Important insight"
            )
        ]

        let md = NotesExportService.exportAsMarkdown(annotations: annotations)

        XCTAssertTrue(md.contains("**[2:05]**"))
        XCTAssertTrue(md.contains("Important insight"))
    }

    func test_exportAsMarkdown_includesTranscriptAsBlockquote() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 30,
                noteText: "Note about this",
                transcriptText: "The speaker said something"
            )
        ]

        let md = NotesExportService.exportAsMarkdown(annotations: annotations)
        XCTAssertTrue(md.contains("> \"The speaker said something\""))
    }

    func test_exportAsMarkdown_includesChapterTitle() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 30,
                noteText: "Note",
                chapterTitle: "Chapter 3: Testing"
            )
        ]

        let md = NotesExportService.exportAsMarkdown(annotations: annotations)
        XCTAssertTrue(md.contains("· Chapter 3: Testing"))
    }

    func test_exportAsMarkdown_includesHashtags() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 30,
                noteText: "Note",
                tags: ["idea", "quote"]
            )
        ]

        let md = NotesExportService.exportAsMarkdown(annotations: annotations)
        XCTAssertTrue(md.contains("#idea"))
        XCTAssertTrue(md.contains("#quote"))
    }

    func test_exportAsMarkdown_multipleNotesHaveSeparator() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 10,
                noteText: "First"
            ),
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 20,
                noteText: "Second"
            )
        ]

        let md = NotesExportService.exportAsMarkdown(annotations: annotations)
        // Should have separator between notes but not after the last one
        let separatorCount = md.components(separatedBy: "---\n\n").count - 1
        // YAML frontmatter uses "---" too, but the note separator is "---\n\n"
        XCTAssertTrue(separatorCount >= 1, "Should have separators between notes")
    }

    func test_exportAsMarkdown_excludesDeletedAnnotations() {
        let deleted = makeAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 10,
            noteText: "Deleted note"
        )
        deleted.isSoftDeleted = true

        let kept = makeAnnotation(
            episodeUrl: "https://example.com/ep.mp3",
            podcastUrl: "https://example.com/feed.xml",
            timestampSec: 20,
            noteText: "Kept note"
        )

        let md = NotesExportService.exportAsMarkdown(annotations: [deleted, kept])
        XCTAssertFalse(md.contains("Deleted note"))
        XCTAssertTrue(md.contains("Kept note"))
    }

    // MARK: - Obsidian URI

    func test_obsidianURI_returnsNilForEmptyVault() {
        let url = NotesExportService.obsidianURI(markdown: "# Test", vaultName: "")
        XCTAssertNil(url)
    }

    func test_obsidianURI_buildsCorrectScheme() {
        let url = NotesExportService.obsidianURI(markdown: "# Notes", vaultName: "MyVault")
        XCTAssertNotNil(url)
        XCTAssertEqual(url?.scheme, "obsidian")
    }

    func test_obsidianURI_includesVaultName() {
        let url = NotesExportService.obsidianURI(markdown: "# Notes", vaultName: "MyVault")
        XCTAssertNotNil(url)
        let urlString = url!.absoluteString
        XCTAssertTrue(urlString.contains("vault=MyVault"), "URI should include vault name")
    }

    func test_obsidianURI_includesNotePath() {
        let url = NotesExportService.obsidianURI(markdown: "# Notes", vaultName: "MyVault")
        let urlString = url!.absoluteString
        XCTAssertTrue(urlString.contains("name=YourPods"), "URI should include 'YourPods Notes' path")
    }

    func test_obsidianURI_includesContent() {
        let url = NotesExportService.obsidianURI(markdown: "Hello World", vaultName: "V")
        let urlString = url!.absoluteString
        XCTAssertTrue(urlString.contains("content="), "URI should include content parameter")
    }

    // MARK: - Time Formatting

    func test_formatTime_minutesAndSeconds() {
        XCTAssertEqual(NotesExportService.formatTime(125.5), "2:05")
        XCTAssertEqual(NotesExportService.formatTime(0), "0:00")
        XCTAssertEqual(NotesExportService.formatTime(59), "0:59")
        XCTAssertEqual(NotesExportService.formatTime(60), "1:00")
    }

    func test_formatTime_hours() {
        XCTAssertEqual(NotesExportService.formatTime(3600), "1:00:00")
        XCTAssertEqual(NotesExportService.formatTime(3661), "1:01:01")
        XCTAssertEqual(NotesExportService.formatTime(7200), "2:00:00")
    }

    // MARK: - Nextcloud Markdown Export

    func test_nextcloudMarkdownExport_returnsNilForEmpty() {
        let result = NotesExportService.exportAsNextcloudMarkdown(annotations: [])
        XCTAssertNil(result)
    }

    func test_nextcloudMarkdownExport_returnsDataForAnnotations() {
        let annotations = [
            makeAnnotation(
                episodeUrl: "https://example.com/ep.mp3",
                podcastUrl: "https://example.com/feed.xml",
                timestampSec: 30,
                noteText: "A note"
            )
        ]
        let result = NotesExportService.exportAsNextcloudMarkdown(annotations: annotations)
        XCTAssertNotNil(result)
        let content = String(data: result!, encoding: .utf8)!
        XCTAssertTrue(content.contains("A note"))
        XCTAssertFalse(content.contains("podcast:"), "No YAML frontmatter")
    }

    // MARK: - Helpers

    // MARK: - EDGE: untitled-episode collision

    /// Two untitled episodes of the same podcast must not resolve to the same
    /// Obsidian path. They did, and the export writes with overwrite=true, so
    /// the second export silently destroyed the first.
    func test_obsidianPerEpisodeURI_doesNotCollide_forTwoUntitledEpisodesOfSamePodcast() throws {
        let a = Annotation(episodeUrl: "https://example.com/ep-a.mp3",
                           podcastUrl: "https://example.com/feed.xml",
                           timestampSec: 10, noteText: "note a",
                           podcastTitle: "The Show", episodeTitle: nil)
        let b = Annotation(episodeUrl: "https://example.com/ep-b.mp3",
                           podcastUrl: "https://example.com/feed.xml",
                           timestampSec: 20, noteText: "note b",
                           podcastTitle: "The Show", episodeTitle: nil)

        let urlA = try XCTUnwrap(NotesExportService.obsidianPerEpisodeURI(notes: [a], vaultName: "V"))
        let urlB = try XCTUnwrap(NotesExportService.obsidianPerEpisodeURI(notes: [b], vaultName: "V"))

        let nameA = try XCTUnwrap(URLComponents(url: urlA, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "name" })?.value)
        let nameB = try XCTUnwrap(URLComponents(url: urlB, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "name" })?.value)

        XCTAssertNotEqual(nameA, nameB,
            "two untitled episodes of the same podcast collided on '\(nameA)' — with overwrite=true the second export destroys the first")
    }

    /// A titled episode's path must not change. This is the regression guard
    /// on the fix above: the fallback may only affect the nil-title case.
    func test_obsidianPerEpisodeURI_isUnchanged_forTitledEpisode() throws {
        let a = Annotation(episodeUrl: "https://example.com/ep-a.mp3",
                           podcastUrl: "https://example.com/feed.xml",
                           timestampSec: 10, noteText: "note a",
                           podcastTitle: "The Show", episodeTitle: "Episode One")
        let url = try XCTUnwrap(NotesExportService.obsidianPerEpisodeURI(notes: [a], vaultName: "V"))
        let name = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "name" })?.value)

        XCTAssertEqual(name, "YourPods Notes/The Show/Episode One",
            "the path for a titled episode must not change")
    }

    func test_exportAsMarkdown_isEachEpisodesFile_followedByABlankLine() {
        let notes = [
            makeAnnotation(episodeUrl: "https://e/b.mp3", podcastUrl: "https://e/feed", timestampSec: 30, noteText: "b2",
                           tags: ["idea"], podcastTitle: "Pod", episodeTitle: "B", durationSec: 60),
            makeAnnotation(episodeUrl: "https://e/a.mp3", podcastUrl: "https://e/feed", timestampSec: 5, noteText: "a1",
                           transcriptText: "quote", podcastTitle: "Pod", episodeTitle: "A"),
            makeAnnotation(episodeUrl: "https://e/b.mp3", podcastUrl: "https://e/feed", timestampSec: 10, noteText: "b1",
                           chapterTitle: "Ch", podcastTitle: "Pod", episodeTitle: "B"),
        ]
        let expected = NotesExportService.exportPerEpisodeFiles(annotations: notes).map { $0.content + "\n" }.joined()
        XCTAssertEqual(NotesExportService.exportAsMarkdown(annotations: notes), expected)
    }

    func test_frontMatter_quotesEveryValue_soTitlesWithColonsStayValidYAML() {
        let md = NotesExportService.exportAsMarkdown(annotations: [
            makeAnnotation(episodeUrl: "https://example.com/ep.mp3", podcastUrl: "https://example.com/feed.xml", timestampSec: 1,
                           noteText: "n", tags: ["idea", "yes"], podcastTitle: "#1 Show",
                           episodeTitle: "Episode 42: The \"Thing\"", durationSec: 3600)])
        let expected = """
            ---
            podcast: "#1 Show"
            episode: "Episode 42: The \\"Thing\\""
            duration: "1:00:00"
            feed: "https://example.com/feed.xml"
            audio: "https://example.com/ep.mp3"
            tags: ["idea", "yes"]
            ---


            """
        XCTAssertTrue(md.hasPrefix(expected), "front matter was:\n\(md.components(separatedBy: "---\n\n").first ?? md)")
    }

    private func makeAnnotation(
        episodeUrl: String,
        podcastUrl: String,
        timestampSec: Double,
        noteText: String,
        chapterTitle: String? = nil,
        transcriptText: String? = nil,
        color: String? = nil,
        tags: [String] = [],
        podcastTitle: String? = nil,
        episodeTitle: String? = nil,
        durationSec: Double? = nil
    ) -> Annotation {
        Annotation(
            episodeUrl: episodeUrl,
            podcastUrl: podcastUrl,
            timestampSec: timestampSec,
            noteText: noteText,
            chapterTitle: chapterTitle,
            transcriptText: transcriptText,
            color: color,
            tags: tags,
            podcastTitle: podcastTitle,
            episodeTitle: episodeTitle,
            durationSec: durationSec
        )
    }
}

// MARK: - The export menu (views-other-6, -7)

final class NotesObsidianExportTests: XCTestCase {
    private func note(_ episode: String, at seconds: Double, tags: [String] = []) -> Annotation {
        Annotation(episodeUrl: "https://e.example/\(episode).mp3", podcastUrl: "https://e.example/feed",
                   timestampSec: seconds, noteText: "note \(episode) \(seconds)", tags: tags,
                   podcastTitle: "Pod", episodeTitle: "Episode \(episode)")
    }

    /// `obsidian://new` and the daily-note append carry ONE episode's note. Handed the notes of several
    /// episodes, the per-episode URI took the path from the newest note and the heading from the earliest,
    /// listed everyone's notes under it, and added overwrite=true over the listener's correct earlier export.
    func test_severalEpisodesInView_neverGoToTheSingleEpisodeBuilders() {
        let notes = [note("a", at: 30), note("b", at: 5), note("a", at: 10)]
        for mode in [ObsidianExportMode.perEpisode, .dailyNote, .shareSheet] {
            guard case .shareFiles(let files) = NotesObsidianExport.action(for: notes, mode: mode, vaultName: "Vault") else {
                return XCTFail("\(mode): several episodes must export one file each")
            }
            XCTAssertEqual(files.count, 2, "\(mode)")
            XCTAssertEqual(Set(files.map(\.filename)), ["Episode a.md", "Episode b.md"], "\(mode)")
            let a = files.first { $0.filename == "Episode a.md" }?.content ?? ""
            XCTAssertTrue(a.contains("note a 10.0") && a.contains("note a 30.0") && !a.contains("note b"), "\(mode): a file holds its own episode only")
        }
    }

    func test_oneEpisodeInView_opensObsidianAsBefore() throws {
        let notes = [note("a", at: 30), note("a", at: 10)]
        guard case .open(let url) = NotesObsidianExport.action(for: notes, mode: .perEpisode, vaultName: "Vault") else {
            return XCTFail("a single episode is what the URI is for")
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(url.host, "new")
        XCTAssertEqual(items.first { $0.name == "vault" }?.value, "Vault")
        XCTAssertEqual(items.first { $0.name == "overwrite" }?.value, "true")
        guard case .open(let daily) = NotesObsidianExport.action(for: notes, mode: .dailyNote, vaultName: "Vault") else {
            return XCTFail("a single episode appends to the daily note")
        }
        XCTAssertEqual(daily.host, "advanced-uri")
    }

    func test_nothingToExport() {
        XCTAssertTrue({ if case .nothing = NotesObsidianExport.action(for: [], mode: .perEpisode, vaultName: "V") { true } else { false } }())
        let deleted = note("a", at: 1)
        deleted.isSoftDeleted = true
        XCTAssertTrue({ if case .nothing = NotesObsidianExport.action(for: [deleted], mode: .shareSheet, vaultName: "V") { true } else { false } }())
    }
}

final class NotesFileBundleTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("notes-bundle-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// "Export .md Files" wrote and shared only the first episode's file, so a backup of ten episodes held one.
    func test_severalFiles_areAllShared_inOneArchive() throws {
        let files = ["One", "Two", "Three"].map { NotesExportService.ExportedNoteFile(filename: "\($0).md", content: "# \($0)\n") }
        let url = try XCTUnwrap(NotesFileBundle.shareableURL(for: files, in: directory))
        XCTAssertEqual(url.pathExtension, "zip")
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(bytes.prefix(2), Data("PK".utf8), "a zip archive")
        for name in ["One.md", "Two.md", "Three.md"] {
            XCTAssertNotNil(bytes.range(of: Data(name.utf8)), "\(name) is in the archive")
        }
    }

    func test_oneFile_isSharedAsThatFile() throws {
        let url = try XCTUnwrap(NotesFileBundle.shareableURL(for: [.init(filename: "Only.md", content: "# Only\n")], in: directory))
        XCTAssertEqual(url.lastPathComponent, "Only.md")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Only\n")
    }

    func test_twoEpisodesWithTheSameTitle_doNotOverwriteEachOther() throws {
        let files = [NotesExportService.ExportedNoteFile(filename: "Same.md", content: "first"),
                     NotesExportService.ExportedNoteFile(filename: "Same.md", content: "second")]
        let url = try XCTUnwrap(NotesFileBundle.shareableURL(for: files, in: directory))
        let bytes = try Data(contentsOf: url)
        XCTAssertNotNil(bytes.range(of: Data("Same.md".utf8)))
        XCTAssertNotNil(bytes.range(of: Data("Same 2.md".utf8)), "the second keeps its own name")
    }

    func test_nothingToShare() throws {
        XCTAssertNil(try NotesFileBundle.shareableURL(for: [], in: directory))
    }
}
