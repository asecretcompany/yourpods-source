import XCTest
import CoreTransferable
import UniformTypeIdentifiers
@testable import YourPods

/// The drag payload a row hands the system: the private in-app token, plus the downloaded audio file
/// for Finder on the Mac. The token keeps its own guards (`EpisodeDragTokenTests`); these pin what the
/// file half may and may not offer.
final class EpisodeDragPayloadTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("EpisodeDragPayloadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func audioFile(_ bytes: String = "ID3-audio-bytes") throws -> URL {
        let url = directory.appendingPathComponent("a1b2c3.mp3")
        try Data(bytes.utf8).write(to: url)
        return url
    }

    // MARK: - Representations

    func test_payloadWithoutFile_offersNoAudio() throws {
        guard #available(iOS 18.2, macOS 15.2, *) else { throw XCTSkip("exportedContentTypes(_:) needs iOS 18.2") }
        let payload = EpisodeDragPayload(token: EpisodeDragToken(id: UUID()), file: nil)
        XCTAssertFalse(payload.exportedContentTypes(.all).contains(.audio))
        XCTAssertFalse(payload.exportedContentTypes(.all).contains(where: { $0.conforms(to: .audio) }))
    }

    func test_payloadWithFile_offersAudio() throws {
        guard #available(iOS 18.2, macOS 15.2, *) else { throw XCTSkip("exportedContentTypes(_:) needs iOS 18.2") }
        let file = EpisodeFileExport(source: try audioFile(), fileName: "Show - Episode.mp3")
        let payload = EpisodeDragPayload(token: EpisodeDragToken(id: UUID()), file: file)
        XCTAssertTrue(payload.exportedContentTypes(.all).contains(.audio))
    }

    func test_audioExport_isTheDownloadedFilesBytes() async throws {
        guard #available(iOS 18.2, macOS 15.2, *) else { throw XCTSkip("exported(as:) needs iOS 18.2") }
        let source = try audioFile("exact-bytes")
        let payload = EpisodeDragPayload(token: EpisodeDragToken(id: UUID()),
                                         file: EpisodeFileExport(source: source, fileName: "Show - Episode.mp3"))
        let data = try await payload.exported(as: .audio)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "exact-bytes")
        // The receiver gets a copy; the download stays where the app keeps it.
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func test_inAppRepresentation_isStillOnlyTheOpaqueToken() async throws {
        guard #available(iOS 18.2, macOS 15.2, *) else { throw XCTSkip("exported(as:) needs iOS 18.2") }
        let uuid = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let payload = EpisodeDragPayload(token: EpisodeDragToken(id: uuid),
                                         file: EpisodeFileExport(source: try audioFile(), fileName: "x.mp3"))
        let data = try await payload.exported(as: .episodeDrag)
        XCTAssertEqual(try JSONDecoder().decode(EpisodeDragToken.self, from: data).id, uuid)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"id\":\"11111111-2222-3333-4444-555555555555\"}")
    }

    /// The Up Next drop reads `EpisodeDragToken`, not the payload: a dragged payload must still load as one.
    func test_Scenario_inAppDrop_loadsTheTokenFromThePayload() async throws {
        let uuid = UUID()
        let payload = EpisodeDragPayload(token: EpisodeDragToken(id: uuid),
                                         file: EpisodeFileExport(source: try audioFile(), fileName: "x.mp3"))
        let provider = NSItemProvider()
        provider.register(payload)
        let token: EpisodeDragToken = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: EpisodeDragToken.self) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(token.id, uuid)
    }

    // MARK: - File name

    func test_fileName_isReadableAndSafeForFinder() {
        let cases: [(podcast: String?, episode: String?, fallback: String, ext: String, expected: String)] = [
            ("The Show", "Ep 1", "a1b2", "mp3", "The Show - Ep 1.mp3"),
            ("A/B Radio", "Part 1: Intro", "a1b2", "m4a", "A-B Radio - Part 1- Intro.m4a"),
            (nil, "Solo", "a1b2", "mp3", "Solo.mp3"),
            ("  ", "Solo", "a1b2", "mp3", "Solo.mp3"),
            ("The Show", nil, "a1b2", "mp3", "The Show - a1b2.mp3"),
            ("The Show", " \n ", "a1b2", "mp3", "The Show - a1b2.mp3"),
            ("The Show", "Line one\nline\ttwo", "a1b2", "mp3", "The Show - Line one line two.mp3"),
            (nil, ".hidden", "a1b2", "mp3", "hidden.mp3"),
            ("The Show", "Ep 1", "a1b2", "", "The Show - Ep 1.mp3"),
            ("The Show", "Ep 1", "a1b2", "MP3", "The Show - Ep 1.MP3"),
            ("The Show", "Ep 1", "a1b2", "mp4", "The Show - Ep 1.mp4"),
            // The extension comes from the feed's enclosure URL. Dropped in Finder, a hostile feed's
            // `.terminal` or `.fileloc` would run on a double-click: only audio and video keep theirs.
            ("The Show", "Ep 1", "a1b2", "terminal", "The Show - Ep 1.mp3"),
            ("The Show", "Ep 1", "a1b2", "fileloc", "The Show - Ep 1.mp3"),
            ("The Show", "Ep 1", "a1b2", "command", "The Show - Ep 1.mp3"),
            ("The Show", "Ep 1", "a1b2", "app", "The Show - Ep 1.mp3"),
            ("The Show", "Ep 1", "a1b2", "html", "The Show - Ep 1.mp3"),
        ]
        for row in cases {
            XCTAssertEqual(EpisodeFileExport.fileName(podcast: row.podcast, episode: row.episode,
                                                      fallback: row.fallback, fileExtension: row.ext),
                           row.expected, "\(row)")
        }
    }

    func test_EDGE_fileName_capsVeryLongTitles() {
        let name = EpisodeFileExport.fileName(podcast: String(repeating: "p", count: 400),
                                              episode: String(repeating: "e", count: 400),
                                              fallback: "a1b2", fileExtension: "mp3")
        XCTAssertLessThanOrEqual(name.utf8.count, 255, "APFS caps a file name at 255 bytes")
        XCTAssertTrue(name.hasSuffix(".mp3"))
    }

    func test_forDownload_namesTheFileAfterTheEpisode() throws {
        let source = try audioFile()
        let file = EpisodeFileExport(download: source, podcast: "The Show", episode: "Ep 1")
        XCTAssertEqual(file?.source, source)
        XCTAssertEqual(file?.fileName, "The Show - Ep 1.mp3")
        XCTAssertNil(EpisodeFileExport(download: nil, podcast: "The Show", episode: "Ep 1"))
    }
}
