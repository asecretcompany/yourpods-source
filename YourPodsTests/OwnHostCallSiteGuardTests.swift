// YourPodsTests/OwnHostCallSiteGuardTests.swift
import XCTest

/// Pins every source file whose string literals name our host (`yourpods.app`), with the role the
/// name plays there, so a new call site cannot appear unnoticed. The Getting Started card tells a
/// listener with no YourPods account that the app "doesn't contact our servers on its own"; this is
/// the guard under that sentence.
///
/// A file fails the guard when it names the host and is not in ``allowList``, when its count differs
/// from the row, or when its row finds nothing (a stale row: the name moved, or the file did).
/// Counts are occurrences, case-insensitive, inside string-literal text only; comments and code
/// outside literals are not counted. Paths are repo-relative, as `SourceScanning.swiftSources`
/// returns them. A missing root throws, so a moved folder fails the test instead of passing empty.
///
/// The role is a reviewer's reading of the hit line, recorded so the next reviewer can see why the
/// file is allowed. The test cannot check it, except that the `.request` files are pinned by name
/// (`test_onlyTheKnownFilesAreRequests`):
/// - ``Role/request``: builds a request to a host we run. Only listener-started or account-gated
///   code belongs here, and each row says which.
/// - ``Role/browserLink``: a URL handed to the system `openURL` / `Link`; the app makes no request.
/// - ``Role/wordsOnly``: the name appears in copy, a User-Agent, an account key or a comparison;
///   nothing is requested.
///
/// How the counter can be wrong, and what catches it. `SourceScanning.masked` toggles its string state
/// on every quote, so a literal it misreads loses its mentions silently:
/// - Multi-line (`"""`) bodies are read by a line heuristic (``quotesInMultilineBodiesNeutralized(_:)``).
///   A file where it ends inside a body fails the guard. A misreading that ends balanced does not
///   trip that check.
/// - Raw single-line literals (`#"…"#`) count correctly unless they hold an inner quote or end in a
///   backslash.
/// - So each file is also read raw: the host counted on every line whose trimmed text does not start
///   with `//`, `*` or `/*` (``missedMentions(in:)``). The guard fails when that raw count exceeds the
///   literal count, naming both and the raw lines. It catches a mention hidden by a quote inside a
///   multi-line or raw literal, by a nested string in an interpolation, or by a comment-looking
///   `"""` on a code line. It errs only toward a loud failure: a mention in a trailing comment after
///   code also fails; put it on a comment line of its own.
///
/// What this guard cannot see:
/// - Any host but `yourpods.app`. `AppURLs.support` (`https://asc.is/support`, in
///   `Models/AccountTypeDescriptions.swift`) is a second publisher-run host; it is opened only
///   through `Link` / `openURL`.
/// - URLs a YourPods server returns at runtime (`manageUrl`, the CDN transcript and chapter files):
///   they never appear as source literals.
/// - Requests to a profile's own `baseUrl` (`YourPodsProClient`). For a YourPods profile the host is
///   named in source, in `SyncSetupConnector` (a `.request` row); for any other profile it comes
///   from the listener, so no source file names it.
/// - Third parties: Firebase, App Check, RevenueCat.
/// - Non-Swift files are not scanned. Today only `Localizable.xcstrings` names the host, as copy.
/// - A host assembled from pieces, or reached through a constant declared elsewhere: a file that
///   uses such a constant without naming the host is not a hit.
/// - Swift outside the seven ``roots``. Nothing compares them with `project.yml`, so a new target's
///   source root must be added here by hand (`YourPodsAgentKit/Sources` is the package the Mac app
///   and `YourPodsMCP` link; it names no host today).
final class OwnHostCallSiteGuardTests: XCTestCase {

    /// What a mention of our host does in the file that holds it.
    enum Role {
        /// Builds a request to our host.
        case request
        /// A link opened in the browser; no request from the app.
        case browserLink
        /// Copy, a User-Agent, an account key or a comparison; nothing is requested.
        case wordsOnly
    }

    /// The production source roots (repo-relative) scanned for the host.
    static let roots = [
        "YourPods/YourPods", "YourPodsWatch", "YourPodsWidgets", "YourPodsComplication",
        "YourPodsMenuBarKit", "YourPodsMCP", "YourPodsAgentKit/Sources"
    ]

    /// The text searched for, lowercase.
    static let host = "yourpods.app"

    /// Every file that names the host: repo-relative path, role, and how many times.
    static let allowList: [(file: String, role: Role, count: Int)] = [
        // MARK: request
        // The share link: the one request a listener starts that reaches us with no account (App Check path).
        ("YourPods/YourPods/Networking/ShareClient.swift", .request, 1),
        // The YourPods server address of a new account profile; used only once a YourPods account is chosen.
        ("YourPods/YourPods/Services/Sync/SyncSetupConnector.swift", .request, 1),
        // The default `baseUrl` argument of `promoteVaultToPro`, which needs a YourPods client.
        ("YourPods/YourPods/State/PodcastManager.swift", .request, 1),
        // The two public What's New and News files, fetched on the app's own initiative, so account-gated:
        // `AnnouncementStore.refreshIfDue()` asks `AnnouncementFetchPolicy.mayFetch` before every refresh (a YourPods account, or
        // News from YourPods switched on, which hides the isolation note). Pinned by
        // `AnnouncementStoreTests.test_wheneverTheIsolationNoteShows_andOptInIsOff_refreshMakesNoRequest`: zero requests wherever
        // `GetStartedIsolationNote.shows` is true and the opt-in is off. The app's one store reads its gate through
        // `AnnouncementGateInputs.read(from:)` over the live settings, pinned by
        // `AnnouncementWiringTests.test_theAppBuildsOneStore_withTheLiveGate`, and asks only on a return to the foreground
        // (`AnnouncementWiringTests.test_refreshIsAsked_onlyInTheActiveBranch_andCancelledOnBackground`). The URL literal lives in
        // this one file.
        ("YourPods/YourPods/Networking/AnnouncementRequests.swift", .request, 1),

        // MARK: browserLink
        // Account types, terms and privacy URLs, opened with `Link` / `openURL`.
        ("YourPods/YourPods/Models/AccountTypeDescriptions.swift", .browserLink, 3),
        // The Ultra example share page, opened with the system `openURL`.
        ("YourPods/YourPods/Models/GetStarted/GetStartedLinks.swift", .browserLink, 1),
        // The P3 explainer page behind a `Link`, and the two lines of copy and hint that name it.
        ("YourPods/YourPods/Views/P3SettingsView.swift", .browserLink, 3),
        // The "Learn more about Ultra" page, behind a `Link` that is switched off.
        ("YourPods/YourPods/Services/Entitlements/PlanChoicePolicy.swift", .browserLink, 1),
        // The web account page for a Pro billed on the web, behind a `Link`.
        ("YourPods/YourPods/Services/Entitlements/UltraOfferPolicy.swift", .browserLink, 1),
        // The same web account page as sample data for the Ultra offer previews.
        ("YourPods/YourPods/Views/Ultra/UltraOfferPreview.swift", .browserLink, 1),

        // MARK: wordsOnly
        // The product token of the User-Agent, and the first-party host it is compared with.
        ("YourPods/YourPods/Networking/HTTPUserAgent.swift", .wordsOnly, 2),
        // Server host names recognised in a stored address, and the key they share.
        ("YourPods/YourPods/Models/SavedLists/SavedListAccountKey.swift", .wordsOnly, 4),
        // Host names in connection-failure copy and its translator comments.
        ("YourPods/YourPods/Utils/ErrorCopy.swift", .wordsOnly, 3),
        // The `yourpods:` XML namespace identifier written into an OPML export, never fetched.
        ("YourPods/YourPods/Services/OPMLService.swift", .wordsOnly, 1),
        // A sample server host in an Ultra offer preview.
        ("YourPods/YourPods/Views/Ultra/UltraChoicePreview.swift", .wordsOnly, 1),
        // Copy that says which hosts the app talks to, for the data-transparency screen.
        ("YourPods/YourPods/Views/DataTransparencyView.swift", .wordsOnly, 5),
        // The label "View on yourpods.app" of a link whose URL is `AppURLs.accountTypes`.
        ("YourPods/YourPods/Views/AboutSyncView.swift", .wordsOnly, 1),
        // The domain a profile host is compared with to decide whether the isolation note shows.
        ("YourPods/YourPods/Models/GetStarted/GetStartedIsolationNote.swift", .wordsOnly, 1),
        // The one web host a What's New or News link may open: a link's host is compared with it; nothing is requested.
        ("YourPods/YourPods/Models/WhatsNew/AnnouncementLinkPolicy.swift", .wordsOnly, 1),
        // The News from YourPods footer names the site it downloads from; nothing is requested.
        ("YourPods/YourPods/Models/WhatsNew/WhatsNewCopy.swift", .wordsOnly, 1)
    ]

    // MARK: - Counting

    /// `c`, with an ASCII capital lowered. Other characters pass through, which keeps every index.
    private static func lowered(_ c: Character) -> Character {
        guard let value = c.asciiValue, value >= 65, value <= 90 else { return c }
        return Character(UnicodeScalar(value + 32))
    }

    /// `source` with every `"` in the body of a multi-line (`"""`) literal replaced by `'`, same length,
    /// same lines. `SourceScanning.masked` toggles its string state on every quote, so an XML or JSON
    /// body such as `<opml xmlns:yourpods="https://yourpods.app/opml">` leaves it in code state, and the
    /// `//` of the URL is blanked as a comment: the hit is lost (`OPMLService`). A body without its own
    /// quotes is one literal to `masked` already. A body runs from a line that ends in `"""` (not a
    /// `//` comment line) to the next line that starts with one. A string nested inside an interpolation
    /// in a body is changed too, so it counts as code.
    ///
    /// This is a line heuristic. If it loses track (a closer line that opens another literal, say) it
    /// can end the file inside a body, and later literals would read as code and their hits vanish.
    /// `closed` is false then, and the guard fails on that file instead of undercounting it.
    static func quotesInMultilineBodiesNeutralized(_ source: String) -> (text: String, closed: Bool) {
        var inBody = false
        var lines: [String] = []
        for line in source.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inBody {
                if trimmed.hasPrefix("\"\"\"") { inBody = false; lines.append(line) }
                else { lines.append(line.replacingOccurrences(of: "\"", with: "'")) }
            } else {
                if !trimmed.hasPrefix("//"), trimmed.hasSuffix("\"\"\"") { inBody = true }
                lines.append(line)
            }
        }
        return (lines.joined(separator: "\n"), !inBody)
    }

    /// The 1-based line of every case-insensitive `yourpods.app` that sits inside string-literal text.
    /// Comments are masked. A match counts only when every one of its characters is literal text:
    /// the text survives `masked(_, keepStrings: true)` and is blanked by `masked(_)`.
    static func hostHitLines(in source: String) -> [Int] {
        let prepared = quotesInMultilineBodiesNeutralized(source).text
        let kept = SourceScanning.masked(prepared, keepStrings: true)
        let blanked = SourceScanning.masked(prepared)
        let length = host.count
        return SourceScanning.indices(of: host, in: kept.map(lowered))
            .filter { start in (start..<start + length).allSatisfy { kept[$0] != blanked[$0] } }
            .map { SourceScanning.line(of: $0, in: kept) }
    }

    /// The 1-based line of every case-insensitive `yourpods.app` on the raw text, once per occurrence,
    /// skipping lines whose trimmed text starts with `//`, `*` or `/*` (comment lines). No literal
    /// parsing, so no quote can hide a mention from it. A mention in a trailing comment after code is
    /// counted: the tripwire errs toward a loud failure.
    static func rawHostLines(in source: String) -> [Int] {
        var lines: [Int] = []
        for (index, line) in source.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") { continue }
            let found = SourceScanning.indices(of: host, in: line.map(lowered)).count
            lines.append(contentsOf: Array(repeating: index + 1, count: found))
        }
        return lines
    }

    /// The tripwire. `nil` when the counter found at least as many string-literal mentions as the raw
    /// text holds outside comment lines; otherwise the lines each side saw, because a mention the
    /// counter misread would be missing from every row.
    static func missedMentions(in source: String) -> (literal: [Int], raw: [Int])? {
        let literal = hostHitLines(in: source)
        let raw = rawHostLines(in: source)
        return raw.count > literal.count ? (literal, raw) : nil
    }

    /// Repo-relative path to the 1-based lines that name the host, for every file that does.
    private func foundHits() throws -> [String: [Int]] {
        let sources = try SourceScanning.swiftSources(under: Self.roots)
        XCTAssertGreaterThan(sources.count, 400, "only \(sources.count) sources found under \(Self.roots): the scanner is misrooted")
        var found: [String: [Int]] = [:]
        for source in sources {
            XCTAssertTrue(Self.quotesInMultilineBodiesNeutralized(source.text).closed,
                          "\(source.path) ends inside a multi-line literal as the counter reads it, so its later literals would be missed. Teach quotesInMultilineBodiesNeutralized this shape")
            let lines = Self.hostHitLines(in: source.text)
            if let missed = Self.missedMentions(in: source.text) {
                XCTFail("\(source.path) names yourpods.app \(missed.raw.count)x outside comment lines (lines \(missed.raw)) but the counter found \(missed.literal.count) in string literals (lines \(missed.literal)). Either a mention sits in a trailing comment (move it to a comment line of its own), or the counter misread a literal: a quote inside a multi-line or raw literal, a string nested in an interpolation. Read those lines and teach hostHitLines the shape")
            }
            if !lines.isEmpty { found[source.path] = lines }
        }
        return found
    }

    // MARK: - The guard

    func test_everyFileThatNamesOurHost_isListedWithItsCount() throws {
        let found = try foundHits()
        let listed = Dictionary(Self.allowList.map { ($0.file, $0) }, uniquingKeysWith: { first, _ in first })

        for (path, lines) in found.sorted(by: { $0.key < $1.key }) {
            guard let row = listed[path] else {
                XCTFail("\(path) names yourpods.app \(lines.count)x in string literals (lines \(lines)) and is not in OwnHostCallSiteGuardTests.allowList. Read each line, decide whether it is a request, a browser link or only words, then add a row. A request the app makes on its own breaks the Getting Started promise")
                continue
            }
            XCTAssertEqual(lines.count, row.count,
                           "\(path) names yourpods.app \(lines.count)x (lines \(lines)); allowList expects \(row.count). Read the changed line before updating the row: a new request is not a words-only change")
        }
        for row in Self.allowList where found[row.file] == nil {
            XCTFail("\(row.file) is in the allowList (\(row.role), expects \(row.count)) but now names yourpods.app 0x in string literals. Remove the row, or fix the path if the file moved")
        }
    }

    func test_allowList_listsEachFileOnce_andNoRowIsEmpty() {
        let files = Self.allowList.map(\.file)
        XCTAssertEqual(files.count, Set(files).count, "a file is listed twice: \(files.filter { f in files.filter { $0 == f }.count > 1 })")
        for row in Self.allowList {
            XCTAssertGreaterThan(row.count, 0, "\(row.file) expects 0 hits: delete the row")
        }
    }

    // MARK: - The counter

    /// What `closed` can and cannot see. A body left open at the end of the file is reported. A pairing
    /// the heuristic got wrong but that a later body re-balances is not: that is the tripwire's job.
    func test_multilineBodies_reportWhenOneIsNeverClosed() {
        let cases: [(name: String, source: String, closed: Bool)] = [
            ("balanced", "let a = \"\"\"\nx\n\"\"\"\nlet b = 1", true),
            ("an opener with no closer", "let a = \"\"\"\nx\nlet b = \"yourpods.app\"", false),
            ("a closer that opens another literal: the second one's closing line reads as an opener",
             "let a = \"\"\"\nx\n\"\"\" + \"\"\"\ny\n\"\"\"", false),
            ("the same, re-balanced by a later body (not detected: the tripwire's job)",
             "let a = \"\"\"\nx\n\"\"\" + \"\"\"\nlet u = \"https://yourpods.app\"\n\"\"\"\nlet b = \"\"\"\ny\n\"\"\"", true)
        ]
        for c in cases {
            XCTAssertEqual(Self.quotesInMultilineBodiesNeutralized(c.source).closed, c.closed, c.name)
        }
    }

    // MARK: - The tripwire

    /// Shapes where the counter loses a real mention without ending inside a multi-line body, so `closed`
    /// stays true. Each row pins what the counter sees today (`literal`) and what the raw text holds
    /// (`raw`); the tripwire must fire. When the counter learns a shape, its row's `literal` changes by
    /// a deliberate edit.
    func test_tripwire_firesWhereTheCounterLosesAMention() {
        let cases: [(name: String, source: String, literal: Int, raw: Int)] = [
            ("a code line whose comment ends in quotes looks like an opener",
             "let a = foo() // see \"\"\"\nlet u = \"https://yourpods.app\"\n\"\"\"", 0, 1),
            ("a nested string in an interpolation in a body",
             "let a = \"\"\"\n<a href=\"\\(url ?? \"https://yourpods.app/x\")\">\n\"\"\"\nlet later = \"https://sync.yourpods.app\"", 0, 2),
            ("a closer that opens another literal, re-balanced by a later body",
             "let a = \"\"\"\nx\n\"\"\" + \"\"\"\nlet u = \"https://yourpods.app\"\n\"\"\"\nlet b = \"\"\"\ny\n\"\"\"", 0, 1),
            ("a raw literal with inner quotes", "let j = #\"{\"u\":\"https://yourpods.app\"}\"#", 0, 1),
            ("a raw literal that ends in a backslash", "let p = #\"\\\"#\nlet u = \"https://yourpods.app\"", 0, 1),
            ("a mention in a trailing comment (errs loud)", "let x = 1 // yourpods.app", 0, 1)
        ]
        for c in cases {
            XCTAssertEqual(Self.hostHitLines(in: c.source).count, c.literal, "\(c.name): literal count")
            XCTAssertEqual(Self.rawHostLines(in: c.source).count, c.raw, "\(c.name): raw count")
            XCTAssertNotNil(Self.missedMentions(in: c.source), "\(c.name): the tripwire must fire")
        }
    }

    /// The tripwire is quiet when the counter saw every mention: literals, quoted multi-line bodies,
    /// and every form of comment line.
    func test_tripwire_staysQuietWhenTheCounterSawEveryMention() {
        let cases: [(name: String, source: String, raw: Int)] = [
            ("no mention", "let x = 1", 0),
            ("a plain literal", "let u = \"https://sync.yourpods.app/x\"", 1),
            ("comment lines", "// yourpods.app\n/// yourpods.app\n/* yourpods.app\n * yourpods.app\n */\nlet x = 1", 0),
            ("a quoted multi-line body",
             "var x = \"\"\"\n    <opml version=\"2.0\" xmlns:y=\"https://yourpods.app/opml\">\n    \"\"\"", 1)
        ]
        for c in cases {
            XCTAssertEqual(Self.rawHostLines(in: c.source).count, c.raw, "\(c.name): raw count")
            XCTAssertNil(Self.missedMentions(in: c.source), "\(c.name): the tripwire must stay quiet")
        }
    }

    // MARK: - The request pin

    /// `Role` is only a label, so the one role that carries the promise is pinned: the files that build a
    /// request to a host we run. Another is a deliberate edit here. The fourth, `AnnouncementRequests`, was added on 2026-12-05 by
    /// design (account holders fetch What's New and News, everyone else only after opting in).
    func test_onlyTheKnownFilesAreRequests() {
        let expected: Set<String> = [
            "YourPods/YourPods/Networking/ShareClient.swift",
            "YourPods/YourPods/Services/Sync/SyncSetupConnector.swift",
            "YourPods/YourPods/State/PodcastManager.swift",
            "YourPods/YourPods/Networking/AnnouncementRequests.swift"
        ]
        let actual = Set(Self.allowList.filter { $0.role == .request }.map(\.file))
        XCTAssertEqual(actual, expected,
                       "the .request rows are the files that build a request to a host we run, and the Getting Started promise rests on them. A new one needs a look at when it fires (listener-started or account-gated) and at the isolation note's wording (spec: Isolation check) before this set changes. Unexpected: \(actual.subtracting(expected).sorted()); missing: \(expected.subtracting(actual).sorted())")
    }

    /// The cases the guard relies on: comments are masked, literals are kept, code outside a literal
    /// is not text, and the count is per occurrence on the right line.
    func test_hostHitLines_countsStringLiteralTextOnly() {
        let cases: [(name: String, source: String, expected: [Int])] = [
            ("line comment", "// see yourpods.app", []),
            ("doc comment", "/// Opens yourpods.app\nlet x = 1", []),
            ("block comment", "/* yourpods.app\n yourpods.app */\nlet x = 1", []),
            ("trailing comment", "let x = 1 // yourpods.app", []),
            ("string literal", "let u = \"https://sync.yourpods.app/x\"", [1]),
            ("any case", "let u = \"https://Share.YourPods.APP/s\"", [1]),
            ("two on one line", "let a = \"yourpods.app\", b = \"yourpods.app\"", [1, 1]),
            ("later line", "let x = 1\n\nlet u = \"yourpods.app\"", [3]),
            ("literal then comment", "let u = \"yourpods.app\" // yourpods.app", [1]),
            ("code outside a literal", "let host = yourpods.app", []),
            ("literal inside an interpolation", "let u = \"\\(\"yourpods.app\")\"", [1]),
            ("after an interpolation", "let u = \"\\(scheme)://sync.yourpods.app\"", [1]),
            ("raw literal without inner quotes", "let u = #\"https://yourpods.app\"#", [1]),
            ("multi-line literal", "let u = \"\"\"\nhttps://yourpods.app\n\"\"\"\nlet x = 1", [2]),
            ("quoted attribute in a multi-line literal",
             "var x = \"\"\"\n    <opml version=\"2.0\" xmlns:y=\"https://yourpods.app/opml\">\n    \"\"\"\nlet x = 1", [2]),
            ("comment after a multi-line literal", "let u = \"\"\"\na\n\"\"\"\n// yourpods.app\nlet v = \"yourpods.app\"", [5]),
            ("a comment that ends in quotes is not an opener",
             "// \"\"\"\nlet a = \"x\"\nlet u = \"https://yourpods.app\"", [3]),
            ("other host", "let u = \"https://example.com\"", []),
            ("near miss", "let u = \"yourpods-app\"", [])
        ]
        for c in cases {
            XCTAssertEqual(Self.hostHitLines(in: c.source), c.expected, c.name)
        }
    }
}
