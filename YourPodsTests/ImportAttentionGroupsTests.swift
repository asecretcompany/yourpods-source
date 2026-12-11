import XCTest
@testable import YourPods

/// Can't Add is grouped by what to do, in a fixed order, and Spotify and short links share one group.
@MainActor
final class ImportAttentionGroupsTests: XCTestCase {
    private func item(_ problem: ImportProblem, _ title: String) -> ImportAttentionItem {
        ImportAttentionItem(id: UUID(), candidate: ImportCandidate(title: title, origin: .link), problem: problem)
    }

    func test_groups_followTheFixedOrder_andMergeUnsupportedLinks() {
        let items = [item(.notFound, "a"), item(.unsupportedLink(.spotify), "b"), item(.needsPassword, "c"),
                     item(.unreachable, "d"), item(.unsupportedLink(.shortLink), "e"), item(.notAPodcast, "f"),
                     item(.notFound, "g")]
        let groups = ImportAttentionView.groups(items)
        XCTAssertEqual(groups.map(\.kind), [.needsPassword, .unreachable, .notFound, .notAPodcast, .unsupported])
        XCTAssertEqual(groups.first { $0.kind == .notFound }?.items.map(\.candidate.title), ["a", "g"])
        XCTAssertEqual(groups.first { $0.kind == .unsupported }?.items.map(\.candidate.title), ["b", "e"])
    }

    func test_emptyGroups_areLeftOut() {
        XCTAssertEqual(ImportAttentionView.groups([item(.unreachable, "x")]).map(\.kind), [.unreachable])
        XCTAssertTrue(ImportAttentionView.groups([]).isEmpty)
    }

    // MARK: - What Can't Add asks for waits for its sheet to go

    /// Search for It and Try Again each report their request, the sheet closes, and only then does the banner act: with the
    /// Search tab hidden, `searchForPodcast` presents Search as a root sheet, and Try Again opens a review that the root presents as
    /// one, and a sheet can't present while another is still dismissing. A show with no name is still a request (it opens an
    /// empty Search), so "no request" and "a request with no name" differ.
    func test_dismissingTheSheet_runsTheReportedRequestOnce_andAnUnnamedShowIsStillARequest() {
        let rows: [(pending: ImportProgressBanner.PendingAction?, searches: [String?], retries: Int)] = [
            (nil, [], 0),
            (.search(nil), [nil], 0),
            (.search("Daily"), ["Daily"], 0),
            (.retry, [], 1),
        ]
        for row in rows {
            var searches: [String?] = []
            var retries = 0
            let after = ImportProgressBanner.runPendingAction(row.pending, onSearch: { searches.append($0) }, onRetry: { retries += 1 })
            XCTAssertEqual(searches, row.searches, "pending \(String(describing: row.pending))")
            XCTAssertEqual(retries, row.retries, "pending \(String(describing: row.pending))")
            XCTAssertNil(after, "the request is cleared once it has run, so a later dismissal can't repeat it")
            let again = ImportProgressBanner.runPendingAction(after, onSearch: { searches.append($0) }, onRetry: { retries += 1 })
            XCTAssertEqual(searches, row.searches, "a second dismissal ran the search again")
            XCTAssertEqual(retries, row.retries, "a second dismissal retried again")
            XCTAssertNil(again)
        }
    }

    /// The repo's text of the first file ending in `suffix`, comments masked, strings kept when asked.
    private func source(_ suffix: String, keepStrings: Bool = false) throws -> String {
        let files = try SourceScanning.swiftSources(under: ["YourPods/YourPods"])
        let file = try XCTUnwrap(files.first { $0.path.hasSuffix(suffix) }, "\(suffix) not found")
        return String(SourceScanning.prepared(file.text, keepStrings: keepStrings))
    }

    /// What `source` hands `ImportAttentionView(` as arguments, or nil when it builds the view other than exactly once.
    private func attentionViewArguments(in source: String) -> String? {
        let text = SourceScanning.prepared(source)
        let starts = SourceScanning.indices(of: "ImportAttentionView(", in: text)
        guard starts.count == 1 else { return nil }
        let open = starts[0] + "ImportAttentionView".count
        guard let close = SourceScanning.matching(text, open: open) else { return nil }
        return String(text[(open + 1)..<close])
    }

    /// The wiring the helper can't see: the banner hands Can't Add closures that only record the request, and acts on it from the
    /// sheet's `onDismiss:`; Can't Add itself never retries. Passing `onSearch` straight through, or retrying from the sheet, would
    /// present a sheet under one that is still on screen.
    func test_banner_handsCantAddRecordingClosures_andActsFromOnDismiss() throws {
        // The checker first, on a source that does it right and one that passes `onSearch` straight through.
        let recording = "ImportAttentionView(importer: importer, onSearch: { pendingAction = .search($0) }, onRetry: { pendingAction = .retry }, addWithPassword: add)"
        let passThrough = "ImportAttentionView(importer: importer, onSearch: onSearch, onRetry: { importer.retryUnreachable() }, addWithPassword: add)"
        XCTAssertEqual(attentionViewArguments(in: recording)?.contains("onSearch: onSearch"), false)
        XCTAssertEqual(attentionViewArguments(in: passThrough)?.contains("onSearch: onSearch"), true)
        XCTAssertNil(attentionViewArguments(in: "Text(\"no call\")"))

        let banner = try source("Views/Import/ImportProgressBanner.swift")
        let arguments = try XCTUnwrap(attentionViewArguments(in: banner), "the banner doesn't build Can't Add exactly once")
        XCTAssertFalse(arguments.contains("onSearch: onSearch"),
                       "the banner passes its own onSearch to Can't Add, which would present Search under the sheet")
        XCTAssertFalse(arguments.contains("retryUnreachable"), "the banner retries from inside Can't Add's callbacks, under the sheet")
        XCTAssertTrue(arguments.contains(".search(") && arguments.contains(".retry"),
                      "the banner doesn't record both requests for its onDismiss")
        XCTAssertTrue(banner.contains("onDismiss:"), "the Can't Add sheet has no onDismiss, so a reported request never runs")
        XCTAssertTrue(banner.contains("retryUnreachable()"), "nothing runs the retry once the sheet is gone")

        let attention = try source("Views/Import/ImportAttentionView.swift")
        XCTAssertFalse(attention.contains("retryUnreachable"),
                       "Can't Add retries by itself, so the review opens while the sheet is still on screen")
    }

    // MARK: - The password sheet names where the password goes

    /// A show's title comes from the imported file and can say anything, so the sheet shows the host the password is sent to.
    func test_host_isWhereThePasswordGoes_lowercased_andNilForGarbage() {
        let rows: [(url: String, host: String?)] = [
            ("https://Feeds.Example.com/show.xml", "feeds.example.com"),
            ("http://192.168.1.50:8080/rss", "192.168.1.50"),
            ("https://user:secret@Evil.example/feed", "evil.example"),
            ("https://apple.com@evil.example/feed", "evil.example"),
            ("HTTPS://EXAMPLE.COM", "example.com"),
            ("not a url", nil),
            ("feed.example.com/rss", nil),
            ("https://", nil),
            ("", nil),
        ]
        for row in rows {
            XCTAssertEqual(ImportPasswordSheet.host(for: row.url), row.host, row.url)
        }
    }

    /// The sheet shows that host and the HTTP warning ProtectedFeedCard shows, and doesn't refuse HTTP (URLSanitizer's design decision).
    func test_passwordSheet_showsTheHost_andWarnsOnHTTP() throws {
        let text = try source("Views/Import/ImportAttentionView.swift", keepStrings: true)
        let sheet = text.components(separatedBy: "struct ImportPasswordSheet").dropFirst().first ?? ""
        XCTAssertTrue(sheet.contains("feedURL"), "the password sheet isn't given the address")
        XCTAssertTrue(sheet.contains("Self.host(for: feedURL)"), "the password sheet doesn't show the host")
        XCTAssertTrue(sheet.contains("URLSanitizer.isInsecure("), "the password sheet doesn't warn on an http:// address")
        XCTAssertTrue(sheet.contains("Credentials will be sent unencrypted over HTTP. Use HTTPS for security."))
    }

    // MARK: - A failed add is said in the listener's language

    /// `RSSError.errorDescription` is hard-coded English, so the sheet says what the importer says for each failure other than a refused password (tested below).
    func test_errorMessage_isTheTranslatedReason_notTheEnglishDescription() {
        let rows: [(error: Error, problem: ImportProblem)] = [
            (RSSError.httpError(404), .notFound),
            (RSSError.httpError(503), .unreachable),
            (RSSError.invalidURL, .notFound),
            (RSSError.parseFailed("junk"), .notAPodcast),
            (RSSError.emptyFeed, .notAPodcast),
            (URLError(.notConnectedToInternet), .unreachable),
            (ImportProblem.notFound, .notFound),
        ]
        for row in rows {
            let message = ImportPasswordSheet.errorMessage(for: row.error)
            XCTAssertEqual(message, ImportStrings.reason(row.problem), "\(row.error)")
            XCTAssertNotEqual(message, row.error.localizedDescription, "\(row.error) shows its English description")
        }
    }

    /// The listener just typed a username and password, so "Needs a password." (what Can't Add says) is the wrong answer to a refusal.
    /// Only the sheet changes; the other failures keep the importer's reason.
    func test_errorMessage_whenTheTypedPasswordIsRefused_saysSo_andOtherFailuresKeepTheirReason() {
        let wrong = "That username or password didn't work."
        let rows: [(error: Error, expected: String)] = [
            (ImportProblem.needsPassword, wrong),
            (RSSError.authRequired, wrong),
            (RSSError.httpError(401), wrong),
            (ImportProblem.notFound, ImportStrings.reason(.notFound)),
        ]
        for row in rows {
            XCTAssertEqual(ImportPasswordSheet.errorMessage(for: row.error), row.expected, "\(row.error)")
        }
        XCTAssertEqual(ImportStrings.wrongPassword, wrong)
        XCTAssertNotEqual(ImportStrings.wrongPassword, ImportStrings.reason(.needsPassword))
        XCTAssertEqual(ImportStrings.reason(.needsPassword), "Needs a password.", "Can't Add keeps its wording")
    }
}
