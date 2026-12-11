// YourPodsTests/ImportFileReaderTests.swift
import XCTest
@testable import YourPods

/// Content decides, not the extension; 10 MB is the limit; every show becomes a candidate in import-plan order.
final class ImportFileReaderTests: XCTestCase {

    private func opml(_ body: String) -> Data {
        Data(#"<?xml version="1.0"?><opml version="2.0"><body>\#(body)</body></opml>"#.utf8)
    }

    func test_looksLikeOPML_byContent() {
        let cases: [(String, Data, Bool)] = [
            ("xml declaration", Data(#"<?xml version="1.0"?><opml/>"#.utf8), true),
            ("bare opml, capitals", Data("  \n<OPML version=\"1.0\"></OPML>".utf8), true),
            ("UTF-8 BOM", Data([0xEF, 0xBB, 0xBF]) + Data("<opml/>".utf8), true),
            ("an HTML page", Data("<!doctype html><html></html>".utf8), false),
            ("plain text", Data("https://example.com/feed".utf8), false),
            ("empty", Data(), false),
        ]
        for (name, data, expected) in cases {
            XCTAssertEqual(ImportFileReader.looksLikeOPML(data), expected, name)
        }
    }

    func test_read_outcomes() {
        XCTAssertEqual(ImportFileReader.read(Data("<!doctype html><html></html>".utf8), fileName: "page.html"),
                       .problem(.notOPML))
        XCTAssertEqual(ImportFileReader.read(opml(""), fileName: "empty.opml"), .problem(.noPodcasts))
        let big = Data(repeating: 0x20, count: ImportFileReader.maxBytes + 1)
        XCTAssertEqual(ImportFileReader.read(big, fileName: "big.opml"), .problem(.tooLarge))
    }

    /// The forgiving reader reports `recoveredCount == 0` (not nil) when it finds nothing.
    /// A file that looks like OPML but yields no shows is "no podcasts", never "recovered 0".
    func test_read_aFileThatLooksLikeOPMLButYieldsNothing_isNoPodcasts_neverRecoveredZero() {
        let cases: [(String, Data)] = [
            ("truncated, no outlines", Data(#"<?xml version="1.0"?><opml version="2.0"><body><outl"#.utf8)),
            ("malformed, no outlines", Data("<?xml version=\"1.0\"?> & < not xml at all".utf8)),
            ("well formed, only a folder", opml(#"<outline text="Empty folder"/>"#)),
        ]
        for (name, data) in cases {
            XCTAssertEqual(ImportFileReader.read(data, fileName: "x.opml"), .problem(.noPodcasts), name)
        }
    }

    func test_read_aDamagedFileWithShows_reportsHowManyWereRecovered() {
        let data = Data(#"<?xml version="1.0"?><opml><body><outline text="A" xmlUrl="https://a.example.com/feed"/><outline text="B" xmlUrl="https://b.example.com/feed"/><outl"#.utf8)
        guard case .candidates(let candidates, let recovered) = ImportFileReader.read(data, fileName: "cut.opml") else {
            return XCTFail("expected candidates")
        }
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(recovered, 2)
    }

    func test_candidates_followThePlanOrder_withFolderTitleCredentialsAndOrigin() throws {
        let data = opml(#"""
        <outline text="News"><outline text="Daily" xmlUrl="https://bob:pw@a.example.com/feed"/></outline>
        <outline text="Loose" xmlUrl="https://b.example.com/feed"/>
        """#)
        guard case .candidates(let candidates, let recovered) = ImportFileReader.read(data, fileName: "mine.opml") else {
            return XCTFail("expected candidates")
        }
        XCTAssertNil(recovered)
        XCTAssertEqual(candidates.map(\.feedURL), ["https://a.example.com/feed", "https://b.example.com/feed"])
        XCTAssertEqual(candidates.map(\.folder), ["News", nil])
        XCTAssertEqual(candidates.map(\.title), ["Daily", "Loose"])
        XCTAssertEqual(candidates[0].credentials, FeedCredentials(username: "bob", password: "pw"))
        XCTAssertEqual(candidates.map(\.origin), [.file(name: "mine.opml"), .file(name: "mine.opml")])
        XCTAssertEqual(candidates.map(\.problem), [nil, nil])
    }

    /// An address the app can't add still reaches Can't Add with its name, instead of vanishing.
    func test_unaddableAddresses_becomeNotFoundRows() throws {
        let over = "https://e.com/" + String(repeating: "a", count: FeedURLLimit.maxBytes - 13)    // 2,049 bytes
        let data = opml(#"<outline text="Too long" xmlUrl="\#(over)"/><outline text="FTP" xmlUrl="ftp://f.example.com/feed"/>"#)
        guard case .candidates(let candidates, _) = ImportFileReader.read(data, fileName: "x.opml") else {
            return XCTFail("expected candidates")
        }
        XCTAssertEqual(candidates.map(\.title), ["Too long", "FTP"])
        XCTAssertEqual(candidates.map(\.problem), [.notFound, .notFound])
    }

    func test_readFileAt_checksTheSizeBeforeReading_andReadsAFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ImportFileReaderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("subs.OPML")      // capital extension: content decides
        try opml(#"<outline text="A" xmlUrl="https://a.example.com/feed"/>"#).write(to: good)
        guard case .candidates(let candidates, _) = ImportFileReader.read(fileAt: good) else { return XCTFail("expected candidates") }
        XCTAssertEqual(candidates.first?.origin, .file(name: "subs.OPML"))

        XCTAssertEqual(ImportFileReader.read(fileAt: dir.appendingPathComponent("missing.opml")), .problem(.unreadable))
    }

    /// The inbox copy is the app's own, made by the system for this one read, so it is removed whatever
    /// comes of the read (too large, unreadable, read). A file anywhere else is the listener's own and is never touched.
    func test_readFileAt_deletesAnInboxCopyWhateverComesOfTheRead_butNeverAFileElsewhere() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ImportFileReaderTests-\(UUID().uuidString)")
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        let elsewhere = root.appendingPathComponent("Downloads", isDirectory: true)
        for directory in [inbox, elsewhere] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }

        /// A sparse file one byte over the limit: it costs nothing on disk and is refused before it is read.
        func tooLarge(_ url: URL) throws {
            XCTAssertTrue(fm.createFile(atPath: url.path, contents: nil))
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(ImportFileReader.maxBytes + 1))
            try handle.close()
        }
        let list = opml(#"<outline text="A" xmlUrl="https://a.example.com/feed"/>"#)
        let inboxOK = inbox.appendingPathComponent("ok.opml")
        let inboxBig = inbox.appendingPathComponent("big.opml")
        let inboxLocked = inbox.appendingPathComponent("locked.opml")
        let theirOK = elsewhere.appendingPathComponent("ok.opml")
        let theirBig = elsewhere.appendingPathComponent("big.opml")
        try list.write(to: inboxOK)
        try tooLarge(inboxBig)
        try list.write(to: inboxLocked)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: inboxLocked.path)    // exists, can't be opened
        try list.write(to: theirOK)
        try tooLarge(theirBig)

        let cases: [(name: String, url: URL, isCandidates: Bool, problem: ImportFileProblem?, survives: Bool)] = [
            ("an inbox copy that reads", inboxOK, true, nil, false),
            ("an inbox copy that is too large", inboxBig, false, .tooLarge, false),
            ("an inbox copy that can't be opened", inboxLocked, false, .unreadable, false),
            ("the listener's own file that reads", theirOK, true, nil, true),
            ("the listener's own file that is too large", theirBig, false, .tooLarge, true),
        ]
        for c in cases {
            let outcome = ImportFileReader.read(fileAt: c.url, documents: documents, temporaryDirectory: root.appendingPathComponent("tmp"),
                                                bundleIdentifier: "com.example.yourpods")
            switch outcome {
            case .candidates: XCTAssertTrue(c.isCandidates, c.name)
            case .problem(let problem): XCTAssertEqual(problem, c.problem, c.name)
            }
            XCTAssertEqual(fm.fileExists(atPath: c.url.path), c.survives, c.name)
        }
    }

    /// The copy is deleted after reading, so only this app's own inbox may match: `Documents/Inbox` (iOS 18) or
    /// `<tmp>/<bundle id>-Inbox` (where iOS 27 delivers "Copy to YourPods"), the folder itself and nothing deeper or
    /// look-alike. A Mac user's real `~/Documents/Inbox` folder must never match, or opening a file from it would
    /// delete the user's file.
    func test_isInboxCopy_onlyMatchesThisAppsOwnInboxes() {
        let container = "/var/mobile/Containers/Data/Application/X"
        let documents = URL(fileURLWithPath: "\(container)/Documents")
        let temporary = URL(fileURLWithPath: "\(container)/tmp", isDirectory: true)
        let bundle = "com.asecretcompany.yourpods"
        let cases: [(String, Bool)] = [
            ("\(container)/Documents/Inbox/subs.opml", true),
            ("\(container)/tmp/\(bundle)-Inbox/subs.opml", true),
            ("\(container)/Documents/subs.opml", false),
            ("\(container)/tmp/subs.opml", false),
            ("\(container)/tmp/\(bundle)-InboxX/subs.opml", false),
            ("\(container)/tmp/\(bundle)-Inbox/sub/subs.opml", false),
            ("\(container)/tmp/com.other.app-Inbox/subs.opml", false),
            ("/var/mobile/Containers/Data/Application/Y/Documents/Inbox/subs.opml", false),
            ("/var/mobile/Containers/Data/Application/Y/tmp/\(bundle)-Inbox/subs.opml", false),
            ("/Users/me/Documents/Inbox/subs.opml", false),
            ("/Users/me/Downloads/Inbox/subs.opml", false),
            ("/Users/me/Downloads/subs.opml", false),
        ]
        for (path, expected) in cases {
            XCTAssertEqual(ImportFileReader.isInboxCopy(URL(fileURLWithPath: path), documents: documents,
                                                        temporaryDirectory: temporary, bundleIdentifier: bundle),
                           expected, path)
        }
    }
}
