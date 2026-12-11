// YourPodsTests/SearchFieldInputTests.swift
import XCTest
@testable import YourPods

/// The Add Podcasts search field and Add by Link read what's typed with one reader
/// (`ImportLinkReader`), so a link is never sent to the search provider and both entry points route the same way.
final class SearchFieldInputTests: XCTestCase {

    /// A candidate compared by its fields: every candidate gets a fresh `id`.
    private struct Row: Equatable {
        var feedURL: String?
        var appleID: Int?
        var credentials: FeedCredentials?
        var problem: ImportProblem?

        init(feedURL: String? = nil, appleID: Int? = nil, credentials: FeedCredentials? = nil, problem: ImportProblem? = nil) {
            self.feedURL = feedURL
            self.appleID = appleID
            self.credentials = credentials
            self.problem = problem
        }

        init(_ candidate: ImportCandidate) {
            self.init(feedURL: candidate.feedURL, appleID: candidate.appleID, credentials: candidate.credentials,
                      problem: candidate.problem)
        }
    }

    private enum Expected: Equatable {
        case empty, search(String), links([Row]), linkInProgress

        init(_ input: SearchFieldInput) {
            switch input {
            case .empty: self = .empty
            case .search(let query): self = .search(query)
            case .links(let candidates): self = .links(candidates.map(Row.init))
            case .linkInProgress: self = .linkInProgress
            }
        }
    }

    // MARK: - Classify

    func test_classify() {
        let cases: [(name: String, text: String, expected: Expected)] = [
            ("nothing typed", "", .empty),
            ("words", "the daily", .search("the daily")),
            ("words are trimmed", "  history ", .search("history")),
            ("a scheme with no colon is a word", "http", .search("http")),
            ("a feed address", "https://example.com/feed.xml", .links([Row(feedURL: "https://example.com/feed.xml")])),
            ("feed://", "feed://example.com/rss", .links([Row(feedURL: "https://example.com/rss")])),
            ("pcast:", "pcast:example.com/rss", .links([Row(feedURL: "https://example.com/rss")])),
            ("itpc://", "itpc://example.com/rss", .links([Row(feedURL: "https://example.com/rss")])),
            ("podcast:", "podcast:example.com/rss", .links([Row(feedURL: "https://example.com/rss")])),
            ("an Apple Podcasts link", "https://podcasts.apple.com/us/podcast/x/id123456", .links([Row(appleID: 123456)])),
            ("a credentialed feed", "https://user:secret@example.com/feed",
             .links([Row(feedURL: "https://example.com/feed",
                         credentials: FeedCredentials(username: "user", password: "secret"))])),
            ("a bare scheme", "https://", .linkInProgress),
            ("a bare podcast scheme", "feed:", .linkInProgress),
            ("half a password", "https://user:sec", .linkInProgress),
            ("two links on two lines", "https://example.com/a.xml\nhttps://example.com/b.xml",
             .links([Row(feedURL: "https://example.com/a.xml"), Row(feedURL: "https://example.com/b.xml")])),
            ("EDGE: podcast:word is the reader's feed, kept", "podcast:word", .links([Row(feedURL: "https://word")])),
            ("a podcast: then a word is a search", "podcast: history", .search("podcast: history")),
            // An address with no scheme is still never searched.
            ("a scheme-less credentialed address", "user:secret@example.com/feed.xml",
             .links([Row(feedURL: "https://example.com/feed.xml",
                         credentials: FeedCredentials(username: "user", password: "secret"))])),
            ("a scheme-less address with a token", "host.com/rss?auth=SECRET", .links([Row(feedURL: "https://host.com/rss?auth=SECRET")])),
            ("a scheme-less credentials prefix", "user:secret@", .linkInProgress),
            ("a word, then a credentialed address", "Feed: user:secret@host.com/rss", .linkInProgress),
            ("a word, then a scheme with credentials", "x feed:user:secret", .linkInProgress),
            ("an e-mail-like word is a search", "name@thing.com", .search("name@thing.com")),
            ("a label and an e-mail-like word", "show: name@thing", .search("show: name@thing")),
            ("a time is a search", "10:30", .search("10:30")),
            ("a colon word is a search", "re:invent", .search("re:invent")),
            ("a short word is a search", "npr", .search("npr")),
            ("a dotted word with no slash is a search", "a.b", .search("a.b")),
            // A port with nothing after it is a host still being typed, or a password read as a port.
            ("a numeric password read as a port", "https://user:12345", .linkInProgress),
            ("a port and a path is a feed", "https://example.com:8080/feed", .links([Row(feedURL: "https://example.com:8080/feed")])),
            ("a port and no path (accepted cost: such a feed must be typed with its path)", "https://example.com:8080",
             .linkInProgress),
            // A username that is an e-mail address. The reader splits at the last `@`.
            ("an e-mail username, scheme-less", "me@mail.com:secret@host.com/rss",
             .links([Row(feedURL: "https://host.com/rss", credentials: FeedCredentials(username: "me@mail.com", password: "secret"))])),
            ("a word, then an e-mail username", "Feed: me@mail.com:secret@host.com/rss", .linkInProgress),
            ("an e-mail with a path is a search", "me@example.com/feed", .search("me@example.com/feed")),
            // A protocol-relative address.
            ("protocol-relative with credentials", "//user:secret@host/feed",
             .links([Row(feedURL: "https://host/feed", credentials: FeedCredentials(username: "user", password: "secret"))])),
            ("a word, then a protocol-relative address", "x //user:secret@host/feed", .linkInProgress),
            ("two slashes alone are a search", "//", .search("//")),
            ("a comment-like search", "// comment", .search("// comment")),
        ]
        for c in cases {
            XCTAssertEqual(Expected(SearchFieldInput.classify(c.text)), c.expected, c.name)
        }
    }

    /// The address a credentialed link shows is the reader's, with the password removed.
    func test_classify_aCredentialedLink_keepsThePasswordOutOfTheAddress() {
        guard case .links(let candidates) = SearchFieldInput.classify("https://user:secret@example.com/feed") else {
            return XCTFail("a credentialed feed link is a link")
        }
        XCTAssertFalse(candidates.compactMap(\.feedURL).joined().contains("secret"))
        XCTAssertFalse(candidates.compactMap(\.title).joined().contains("secret"))
    }

    /// A credentialed link typed character by character never reaches the search provider.
    func test_noPrefixOfACredentialedLink_isEverASearch() {
        let link = "https://user:secret@example.com/feed.xml"
        for length in 6...link.count {
            let prefix = String(link.prefix(length))
            // The message names the length only, never the typed text.
            XCTAssertTrue(SearchFieldInput.classify(prefix).providerQuery == nil, "prefix of length \(length) would be searched")
        }
    }

    /// A credentialed address typed without a scheme, alone or after a word: once the `@` is typed, no prefix is a search.
    ///
    /// Residual NOT covered, accepted by design: before the `@` is reached, `user:secr` reads like `10:30` or `re:invent`, so a
    /// password typed by hand without a scheme is searched until its `@` arrives. A colon-only rule would stop searching times.
    ///
    /// With an e-mail username (`me@mail.com:secret@…`), the `@` that counts is the last one, before the host. Prefixes
    /// that end before it (`me@mail.com:sec`) are the same accepted hand-typed residual.
    func test_noPrefixWithTheAt_ofASchemelessCredentialedAddress_isEverASearch() {
        let links = ["user:secret@example.com/feed.xml", "x user:secret@example.com/feed.xml",
                     "me@mail.com:secret@host.com/rss", "Feed: me@mail.com:secret@host.com/rss",
                     "//user:secret@host/feed", "x //user:secret@host/feed"]
        for link in links {
            guard let finalAt = link.lastIndex(of: "@") else { return XCTFail("every address here has an @") }
            let atLength = link.distance(from: link.startIndex, to: finalAt) + 1
            for length in atLength...link.count {
                let prefix = String(link.prefix(length))
                // The message names the length only, never the typed text.
                XCTAssertTrue(SearchFieldInput.classify(prefix).providerQuery == nil,
                              "prefix of length \(length) of address \(links.firstIndex(of: link) ?? -1) would be searched")
            }
        }
    }

    func test_providerQuery_isOnlyForASearch() {
        XCTAssertEqual(SearchFieldInput.search("history").providerQuery, "history")
        XCTAssertNil(SearchFieldInput.empty.providerQuery)
        XCTAssertNil(SearchFieldInput.linkInProgress.providerQuery)
        XCTAssertNil(SearchFieldInput.links([ImportCandidate(feedURL: "https://example.com/a.xml", origin: .link)]).providerQuery)
    }

    /// The single-link row shows the reader's address: the password already removed, an unsupported link's cleaned title,
    /// and nothing for an Apple id or for several links.
    func test_linkAddress() {
        let cases: [(name: String, text: String, expected: String?)] = [
            ("a feed", "feed://example.com/rss", "https://example.com/rss"),
            ("a credentialed feed", "https://user:secret@example.com/feed", "https://example.com/feed"),
            ("a credentialed Spotify link", "https://bob:pw@open.spotify.com/show/x", "https://open.spotify.com/show/x"),
            ("an Apple link", "https://podcasts.apple.com/us/podcast/x/id123456", nil),
            ("two links", "https://example.com/a.xml https://example.com/b.xml", nil),
            ("words", "the daily", nil),
            ("a link being typed", "https://", nil),
        ]
        for c in cases {
            XCTAssertEqual(SearchFieldInput.classify(c.text).linkAddress, c.expected, c.name)
        }
    }

    // MARK: - Adding a link

    @MainActor private final class Recorder {
        var resolved: [String] = []
        var presented: [DeepLinkOutcome] = []
        var reviewed: [String] = []
    }

    @MainActor private func adder(_ recorder: Recorder, outcome: DeepLinkOutcome = .failed,
                                  review: LinkAddResult = .shown) -> LinkAdder {
        LinkAdder(resolvePodcast: { feed in recorder.resolved.append(feed); return outcome },
                  present: { recorder.presented.append($0) },
                  openReview: { text in recorder.reviewed.append(text); return review })
    }

    /// Add by Link with nothing readable: no preview, no review; the text stays and the inline message shows.
    @MainActor
    func test_add_nothingReadable_failsInline_andKeepsTheField() async {
        for text in ["", "the daily", "https://", "user:secret@"] {
            let recorder = Recorder()
            let result = await adder(recorder).add(text)
            XCTAssertEqual(result, .failed, "text of length \(text.count)")
            XCTAssertTrue(recorder.resolved.isEmpty && recorder.presented.isEmpty && recorder.reviewed.isEmpty)
        }
        XCTAssertFalse(LinkAddResult.failed.clearsField)
        XCTAssertTrue(LinkAddResult.failed.showsError)
    }

    /// A feed the router can't read is not forwarded: no alert, no closed sheet; the field keeps the link and says so inline.
    @MainActor
    func test_add_previewThatFails_isNotPresented() async {
        let recorder = Recorder()
        let result = await adder(recorder, outcome: .failed).add("https://example.com/feed.xml")
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(recorder.resolved, ["https://example.com/feed.xml"])
        XCTAssertTrue(recorder.presented.isEmpty)
    }

    /// A result acts on the field only while it still holds the text that was added: the field stays editable meanwhile.
    func test_result_actsOnlyOnTheTextThatWasAdded() {
        XCTAssertTrue(LinkAddResult.failed.showsError(fieldNow: "https://a.com/x", added: "https://a.com/x"))
        XCTAssertFalse(LinkAddResult.failed.showsError(fieldNow: "https://a.com/xy", added: "https://a.com/x"),
                       "the listener edited the field while it was being read: no stale message")
        XCTAssertTrue(LinkAddResult.shown.clearsField(fieldNow: "https://a.com/x", added: "https://a.com/x"))
        XCTAssertFalse(LinkAddResult.shown.clearsField(fieldNow: "https://b.com/y", added: "https://a.com/x"),
                       "new text typed meanwhile is not wiped")
        XCTAssertFalse(LinkAddResult.shown.showsError(fieldNow: "t", added: "t"))
        XCTAssertFalse(LinkAddResult.notShown.clearsField(fieldNow: "t", added: "t"))
    }

    @MainActor
    func test_add_previewThatResolves_isPresented_andClearsTheField() async {
        let shared = SharedPodcast(feedUrl: "https://example.com/feed.xml", title: "Show", author: nil, artworkUrl: nil,
                                   podcastDescription: nil)
        for outcome in [DeepLinkOutcome.previewPodcast(shared), .knownPodcast(feed: "https://example.com/feed.xml")] {
            let recorder = Recorder()
            let result = await adder(recorder, outcome: outcome).add("feed://example.com/feed.xml")
            XCTAssertEqual(result, .shown)
            XCTAssertEqual(recorder.presented, [outcome])
            XCTAssertTrue(recorder.reviewed.isEmpty)
        }
        XCTAssertTrue(LinkAddResult.shown.clearsField)
        XCTAssertFalse(LinkAddResult.shown.showsError)
    }

    /// The review route clears the field only when a review will be shown.
    @MainActor
    func test_add_reviewRoute_opensTheReview_withTheTextTheReaderRead() async {
        let cases: [(name: String, text: String, reviewed: String, review: LinkAddResult)] = [
            ("two links", "https://example.com/a.xml https://example.com/b.xml",
             "https://example.com/a.xml https://example.com/b.xml", .shown),
            ("a credentialed link", "https://user:secret@example.com/feed", "https://user:secret@example.com/feed", .shown),
            ("a scheme-less credentialed address is read with https://", "user:secret@example.com/feed.xml",
             "https://user:secret@example.com/feed.xml", .shown),
            ("a review that opens once the sheet has gone", "https://example.com/a.xml https://example.com/b.xml",
             "https://example.com/a.xml https://example.com/b.xml", .notShown),
            ("two links waiting for a profile", "https://example.com/a.xml https://example.com/b.xml",
             "https://example.com/a.xml https://example.com/b.xml", .waitsForProfile),
            ("an Apple link waiting for a profile", "https://podcasts.apple.com/us/podcast/x/id123456",
             "https://podcasts.apple.com/us/podcast/x/id123456", .waitsForProfile),
        ]
        for c in cases {
            let recorder = Recorder()
            let expected = c.review
            let result = await adder(recorder, review: c.review).add(c.text)
            XCTAssertEqual(result, expected, c.name)
            XCTAssertEqual(recorder.reviewed, [c.reviewed], c.name)
            XCTAssertTrue(recorder.resolved.isEmpty, c.name)
        }
        XCTAssertFalse(LinkAddResult.notShown.clearsField)
        XCTAssertFalse(LinkAddResult.notShown.showsError)
    }

    // MARK: - No profile yet (final tap-through FAIL 1)

    /// With no profile the import holds the links until one exists (its deliberate hold), and the press is never silent: the field
    /// keeps the text and says why, and is announced. The result's message applies only while the field still holds that text.
    func test_waitsForProfile_keepsTheText_andSaysWhy() {
        XCTAssertFalse(LinkAddResult.waitsForProfile.clearsField)
        XCTAssertFalse(LinkAddResult.waitsForProfile.showsError, "not a failure: the links were read")
        XCTAssertEqual(LinkAddResult.waitsForProfile.message(fieldNow: "t", added: "t"), SearchLinkCopy.waitsForProfile)
        XCTAssertNil(LinkAddResult.waitsForProfile.message(fieldNow: "t2", added: "t"), "edited meanwhile: no stale message")
        XCTAssertEqual(LinkAddResult.failed.message(fieldNow: "t", added: "t"), SearchLinkCopy.failed)
        XCTAssertNil(LinkAddResult.failed.message(fieldNow: "t2", added: "t"))
        XCTAssertNil(LinkAddResult.shown.message(fieldNow: "t", added: "t"))
        XCTAssertNil(LinkAddResult.notShown.message(fieldNow: "t", added: "t"))
    }

    /// The review route as Add Podcasts runs it. No profile: the links are handed to the import, which holds them, the screen the
    /// field is on stays (a hidden-destination sheet is not closed, so the message has somewhere to show), and the review opens
    /// once a profile exists. With a profile it opens as before, after the sheet has gone when there is one.
    @MainActor
    func test_openReview_withNoProfile_holdsTheLinks_keepsTheSheet_andSaysSo() async {
        let text = "https://example.com/a.xml https://example.com/b.xml"
        for sheetUp in [false, true] {
            let library = FakeImportLibrary()
            library.activeProfileId = nil
            let importer = PodcastImporter(library: library, fetcher: GatedImportFetcher(answers: [:]), resolver: FakeAppleResolver(answers: [:]))
            let nav = NavigationState()
            if sheetUp {
                nav.modalDestination = .addPodcasts
                nav.modalDidAppear()
            }
            XCTAssertEqual(LinkAdder.openReview(text, importer: importer, navigation: nav), .waitsForProfile, "sheet up: \(sheetUp)")
            XCTAssertTrue(importer.hasHeldInput, "the import holds the links (sheet up: \(sheetUp))")
            XCTAssertNil(importer.review)
            XCTAssertEqual(nav.modalDestination, sheetUp ? .addPodcasts : nil, "the screen with the field stays (sheet up: \(sheetUp))")

            library.activeProfileId = "profile-1"
            importer.profileDidChange()
            XCTAssertNotNil(importer.review, "a profile releases the held links into the review (sheet up: \(sheetUp))")
        }

        let library = FakeImportLibrary()
        let importer = PodcastImporter(library: library, fetcher: GatedImportFetcher(answers: [:]), resolver: FakeAppleResolver(answers: [:]))
        XCTAssertEqual(LinkAdder.openReview(text, importer: importer, navigation: NavigationState()), .shown, "with a profile")
        XCTAssertNotNil(importer.review)
        XCTAssertEqual(LinkAdder.openReview(text, importer: nil, navigation: NavigationState()), .notShown, "no importer in this window")
    }

    /// Both fields (the search field's link row and Add by Link) show and announce the result's message, whichever it is.
    func test_bothFields_showAndAnnounceTheMessage() throws {
        let path = "YourPods/YourPods/Views/PodcastSearchView.swift"
        let raw = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        let view = String(SourceScanning.prepared(raw)).filter { !$0.isWhitespace }
        XCTAssertEqual(view.components(separatedBy: "ifletmessage=result.message(fieldNow:").count - 1, 2, "both fields read the message")
        XCTAssertEqual(view.components(separatedBy: "AccessibilityNotification.Announcement(message).post()").count - 1, 2,
                       "and both announce it")
        XCTAssertTrue(view.contains("openReview:{textinLinkAdder.openReview(text,importer:importer,navigation:navigationState)}"),
                      "the live adder takes the tested route")
    }

    // MARK: - Words

    func test_copy() {
        XCTAssertEqual(SearchLinkCopy.addTitle(count: 1), "Add This Link")
        XCTAssertEqual(SearchLinkCopy.addTitle(count: 3), "Add 3 Links")
        XCTAssertEqual(SearchLinkCopy.hint(opensReview: false), "Opens a preview before anything is added.")
        XCTAssertEqual(SearchLinkCopy.hint(opensReview: true), "Lists the podcasts found before anything is added.")
        XCTAssertEqual(SearchLinkCopy.failed, "Couldn't read a podcast at this link. Check the address and try again.")
        XCTAssertEqual(SearchLinkCopy.waitsForProfile,
                       "This device has no profile yet. Add one in Settings → Sync & Account, and the podcasts found here open for review.")
    }

    // MARK: - Route

    func test_route() {
        let plain = ImportCandidate(feedURL: "https://example.com/feed.xml", origin: .link)
        let cases: [(name: String, candidates: [ImportCandidate], expected: LinkAddRoute)] = [
            ("one plain feed", [plain], .preview(feedURL: "https://example.com/feed.xml")),
            ("a feed with credentials",
             [ImportCandidate(feedURL: "https://example.com/feed", credentials: FeedCredentials(username: "u", password: "p"),
                              origin: .link)], .review),
            ("an Apple show", [ImportCandidate(appleID: 123456, origin: .link)], .review),
            ("a Spotify link",
             [ImportCandidate(title: "https://open.spotify.com/show/x", origin: .link, problem: .unsupportedLink(.spotify))],
             .review),
            ("two feeds", [plain, ImportCandidate(feedURL: "https://example.com/b.xml", origin: .link)], .review),
            ("EDGE: a feed the reader flagged", [ImportCandidate(feedURL: "https://example.com/x", origin: .link, problem: .notFound)],
             .review),
            ("EDGE: nothing read", [], .review),
        ]
        for c in cases {
            XCTAssertEqual(LinkAddRoute.route(for: c.candidates), c.expected, c.name)
        }
    }
}
