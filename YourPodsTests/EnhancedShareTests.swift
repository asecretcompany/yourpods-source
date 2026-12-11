import XCTest
@testable import YourPods

/// The Enhanced share item: when it is offered, what the sharer is told after it,
/// and the one Bearer create it sends.
final class EnhancedShareTests: XCTestCase {

    private static let resetsAt = Date(timeIntervalSince1970: 1_793_523_600)   // 2026-11-01T09:00:00Z, the fixture's
    private static let serverURL = URL(string: "https://share.yourpods.app/s/qZ7mK3vR9t")!

    // MARK: - The offer rule

    func test_offer_isMadeOnlyWhenEveryConditionHolds_table() {
        let open = UltraEnhancedShares(limit: 3, used: 1, resetsAt: Self.resetsAt)
        let offer = EnhancedShareOffer(left: 2, limit: 3, resetsAt: Self.resetsAt)
        let rows: [(name: String, isUltra: Bool, state: UltraState?, showcase: Bool, shares: UltraEnhancedShares?,
                    expected: EnhancedShareOffer?)] = [
            ("every condition holds", true, .ready, false, open, offer),
            ("no Ultra flag", false, .ready, false, open, nil),
            ("not unlocked by this account (no row)", true, nil, false, open, nil),
            ("processing", true, .processing, false, open, nil),
            ("available: processed for someone else", true, .available, false, open, nil),
            ("failed", true, .failed, false, open, nil),
            ("unavailable", true, .unavailable, false, open, nil),
            ("a state this build does not know", true, .unknown("queued"), false, open, nil),
            ("a showcase episode: every share of one is enhanced", true, .ready, true, open, nil),
            ("the switch is closed: no enhancedShares", true, .ready, false, nil, nil),
            ("EDGE: none left stays offered", true, .ready, false,
             UltraEnhancedShares(limit: 3, used: 3, resetsAt: Self.resetsAt), EnhancedShareOffer(left: 0, limit: 3, resetsAt: Self.resetsAt)),
            ("EDGE: used past the limit reads none left", true, .ready, false,
             UltraEnhancedShares(limit: 3, used: 7, resetsAt: nil), EnhancedShareOffer(left: 0, limit: 3, resetsAt: nil)),
            ("EDGE: the server's limit, not a hard-coded 3", true, .ready, false,
             UltraEnhancedShares(limit: 5, used: 1, resetsAt: nil), EnhancedShareOffer(left: 4, limit: 5, resetsAt: nil)),
            ("EDGE: a limit of 0 is no feature", true, .ready, false,
             UltraEnhancedShares(limit: 0, used: 0, resetsAt: nil), nil),
        ]
        for row in rows {
            let got = EnhancedShareOffer.resolve(isUltra: row.isUltra, ownEpisodeState: row.state, isShowcase: row.showcase,
                                                 enhancedShares: row.shares, podcastUrl: "https://feeds.example.com/show.xml",
                                                 episodeUrl: "https://cdn.example.com/1.mp3", episodeGuid: "g", feedLogin: .absent)
            XCTAssertEqual(got, row.expected, row.name)
        }
    }

    /// No item where no create would be sent (a private or paid feed, a CDN-signed audio address), as
    /// on the web. The address checks are the tap's own (`sendsEnhancedCreate`); the stored-login half is read off the main actor and
    /// handed in, and until it has answered "none" there is no item.
    func test_offer_isNotMade_whereNoCreateWouldBeSent_table() {
        let open = UltraEnhancedShares(limit: 3, used: 1, resetsAt: Self.resetsAt)
        let offer = EnhancedShareOffer(left: 2, limit: 3, resetsAt: Self.resetsAt)
        let feed = "https://feeds.example.com/show.xml"
        let audio = "https://cdn.example.com/1.mp3"
        let rows: [(name: String, feed: String, audio: String?, guid: String?, login: FeedCredentialPresence?,
                    expected: EnhancedShareOffer?)] = [
            ("a public feed", feed, audio, "g", .absent, offer),
            ("a paid-feed host", "https://www.patreon.com/rss/show", audio, "g", .absent, nil),
            ("a paid-feed host on the audio address", feed, "https://media.supercast.com/1.mp3", "g", .absent, nil),
            ("a feed address carrying a secret", "https://feeds.example.com/show.xml?token=abc", audio, "g", .absent, nil),
            ("a CDN-signed audio address", feed, "https://cdn.example.com/1.mp3?signature=abc", "g", .absent, nil),
            ("credentials in the audio address", feed, "https://user:pw@cdn.example.com/1.mp3", "g", .absent, nil),
            ("a stored feed login", feed, audio, "g", .present, nil),
            ("a feed login that could not be ruled out", feed, audio, "g", .unknown, nil),
            ("EDGE: the stored-login read has not answered yet", feed, audio, "g", nil, nil),
            ("no feed", "", audio, "g", .absent, nil),
            ("neither an audio address nor a guid", feed, nil, nil, .absent, nil),
        ]
        for row in rows {
            let got = EnhancedShareOffer.resolve(isUltra: true, ownEpisodeState: .ready, isShowcase: false, enhancedShares: open,
                                                 podcastUrl: row.feed, episodeUrl: row.audio, episodeGuid: row.guid,
                                                 feedLogin: row.login)
            XCTAssertEqual(got, row.expected, row.name)
        }
    }

    // MARK: - The outcome rule

    private func answer(_ enhanced: Bool?, _ reason: String? = nil, _ left: Int? = nil) -> ShareCreateAnswer {
        ShareCreateAnswer(url: Self.serverURL, enhanced: enhanced, enhancedReason: reason, enhancedLeft: left)
    }

    func test_notice_saysAnAskedShareWentOutPlain_andNothingOtherwise_table() {
        let rows: [(name: String, asked: Bool, answer: ShareCreateAnswer?, expected: EnhancedShareNotice?)] = [
            ("granted", true, answer(true, nil, 2), nil),
            ("showcase, signed in", true, answer(true, nil, 3), nil),
            ("limit_reached has its own line", true, answer(false, "limit_reached", 0), .limitReached),
            ("not_unlocked (also a publisher opt-out)", true, answer(false, "not_unlocked", 3), .notEnhanced),
            ("not_ready", true, answer(false, "not_ready", 3), .notEnhanced),
            ("not_ultra", true, answer(false, "not_ultra"), .notEnhanced),
            ("plain with no reason (a failed read on the server)", true, answer(false), .notEnhanced),
            ("a reason this build does not know", true, answer(false, "taken_down"), .notEnhanced),
            ("EDGE: no enhanced key (an older server) says nothing: absent is not false", true, answer(nil, "limit_reached"), nil),
            ("the create failed: the fallback went out plain", true, nil, .notEnhanced),
            // An ordinary item's answer never produces a "sent as a plain link" line, a
            // showcase share's enhanced: false with the switch off included (its page still shows the Ultra section).
            ("not asked: a showcase share's enhanced: false", false, answer(false), nil),
            ("not asked: a reason is never read", false, answer(false, "limit_reached", 0), nil),
            ("not asked: no answer", false, nil, nil),
            ("not asked: granted", false, answer(true), nil),
        ]
        for row in rows {
            XCTAssertEqual(EnhancedShareNotice.resolve(askedForEnhanced: row.asked, answer: row.answer), row.expected, row.name)
        }
    }

    /// The web's English, verbatim (web parity, 2026-12-02).
    func test_theNoticeLines_andTheItemsWords_areTheWebsEnglish() {
        XCTAssertEqual(EnhancedShareNotice.limitReached.text, "Sent as a plain link: you've used this month's enhanced shares.")
        XCTAssertEqual(EnhancedShareNotice.notEnhanced.text, "Sent as a plain link: this episode can't be shared enhanced right now.")
        XCTAssertEqual(EnhancedShareCopy.menuTitle, "Enhanced share")
        XCTAssertFalse(EnhancedShareCopy.hint.isEmpty)
        for text in [EnhancedShareNotice.limitReached.text, EnhancedShareNotice.notEnhanced.text, EnhancedShareCopy.hint] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("credit"), "say allowance, never credits: \(text)")
        }
    }

    func test_subtitle_countsWhatIsLeft_andAtNoneLeftTellsTheResetDate() {
        let en = Locale(identifier: "en_US")
        let utc = TimeZone(identifier: "UTC")!
        let rows: [(offer: EnhancedShareOffer, expected: String)] = [
            (EnhancedShareOffer(left: 2, limit: 3, resetsAt: Self.resetsAt), "2 of 3 left this month"),
            (EnhancedShareOffer(left: 1, limit: 3, resetsAt: nil), "1 of 3 left this month"),
            (EnhancedShareOffer(left: 4, limit: 5, resetsAt: nil), "4 of 5 left this month"),
            (EnhancedShareOffer(left: 0, limit: 3, resetsAt: Self.resetsAt), "None left · resets Nov 1, 2026"),
            // The web's quirk is not copied: no readable date leaves the reset clause out, never "resets " and nothing.
            (EnhancedShareOffer(left: 0, limit: 3, resetsAt: nil), "None left"),
        ]
        for row in rows {
            XCTAssertEqual(EnhancedShareCopy.subtitle(row.offer, locale: en, timeZone: utc), row.expected)
        }
    }

    // MARK: - The builder: one Bearer create, enhanced: true

    private func request(podcastUrl: String = "https://feeds.example.com/the-long-road.xml",
                         episodeUrl: String? = "https://cdn.example.com/412.mp3", guid: String? = "ep-412") -> ShareRequest {
        ShareRequest(kind: .episode, podcastUrl: podcastUrl, episodeUrl: episodeUrl, episodeGuid: guid, startSec: nil,
                     episodeTitle: "Ep 412", podcastTitle: "The Long Road", episodeLink: "https://site.example.com/412")
    }

    private func builder(_ client: FakeShareClient, token: String? = "jwt", signsOrdinary: Bool = true,
                         credential: FeedCredentialPresence = .absent) -> ShareLinkBuilder {
        ShareLinkBuilder(tokenProvider: FakeAppCheckTokenProvider(result: .success("app-check")), client: client,
                         authProvider: FakeAuthProvider(token: token), feedCredentialPresence: { _ in credential },
                         signsOrdinaryShares: { signsOrdinary })
    }

    private func urls(_ items: [Any]) -> [String] { items.compactMap { ($0 as? URL)?.absoluteString } }

    func test_granted_sendsOneEnhancedBearerCreate_andSharesTheServersLinkWithNoNotice() async throws {
        let client = FakeShareClient(result: .failure(ShareClientError.badResponse))
        client.enhancedResult = .success(answer(true, nil, 2))
        // An Ultra-only account's ordinary shares go unsigned; an Enhanced share is an Ultra action and is signed all the same.
        for signsOrdinary in [true, false] {
            let result = await builder(client, signsOrdinary: signsOrdinary).makeEnhancedItems(for: request())
            guard case .items(let items) = result.outcome else { return XCTFail("signsOrdinary \(signsOrdinary): \(result.outcome)") }
            XCTAssertEqual(urls(items), [Self.serverURL.absoluteString])
            XCTAssertEqual(result.enhancedLeft, 2)
        }
        XCTAssertEqual(client.enhancedPayloads.count, 2)
        XCTAssertEqual(client.enhancedTokens, ["jwt", "jwt"])
        XCTAssertTrue(client.enhancedPayloads.allSatisfy { $0.enhanced && $0.kind == .episode && $0.clipId == nil })
        XCTAssertEqual(client.createCallCount, 0, "never the App Check path: it has no user, so it is never enhanced")
        XCTAssertEqual(client.authenticatedCallCount, 0, "never a second, plain create")
    }

    func test_wentOutPlain_sharesTheServersLink_afterSayingWhy_table() async throws {
        let rows: [(name: String, answer: ShareCreateAnswer, notice: EnhancedShareNotice, left: Int?)] = [
            ("limit_reached", answer(false, "limit_reached", 0), .limitReached, 0),
            ("not_ready", answer(false, "not_ready", 3), .notEnhanced, 3),
            ("no reason", answer(false), .notEnhanced, nil),
        ]
        for row in rows {
            let client = FakeShareClient(result: .failure(ShareClientError.badResponse))
            client.enhancedResult = .success(row.answer)
            let result = await builder(client).makeEnhancedItems(for: request())
            guard case .itemsWithNotice(let items, let notice) = result.outcome else { XCTFail("\(row.name): \(result.outcome)"); continue }
            XCTAssertEqual(urls(items), [Self.serverURL.absoluteString], "\(row.name): the link the server gave, plain or not")
            XCTAssertEqual(client.enhancedPayloads.first?.startSec, nil, "\(row.name): the whole episode (the encoder writes startSec 0)")
            XCTAssertEqual(notice, row.notice, row.name)
            XCTAssertEqual(result.enhancedLeft, row.left, row.name)
            XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, row.name)
        }
    }

    /// A failed create falls back to what Share Episode does (a plain share link, else the episode's own page), and says the link
    /// went out plain. The enhanced create is not retried.
    func test_aFailedCreate_sharesThePlainShare_andSaysItWentOutPlain() async throws {
        for error in [ShareClientError.rejected(429), .rejected(500), .badResponse, .appCheckInvalid] {
            let client = FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/plain")!))
            client.enhancedResult = .failure(error)
            let result = await builder(client).makeEnhancedItems(for: request())
            guard case .itemsWithNotice(let items, let notice) = result.outcome else { XCTFail("\(error): \(result.outcome)"); continue }
            XCTAssertEqual(notice, .notEnhanced, "\(error)")
            XCTAssertEqual(urls(items), ["https://share.yourpods.app/s/plain"], "\(error): Share Episode's own link")
            XCTAssertEqual(client.enhancedPayloads.count, 1, "\(error): one enhanced try")
            XCTAssertTrue(client.authenticatedPayloads.allSatisfy { !$0.enhanced } && client.createPayloads.allSatisfy { !$0.enhanced },
                          "\(error): the fallback is a plain share")
            XCTAssertNil(result.enhancedLeft)
        }
    }

    func test_EDGE_aFailedCreate_inUltraOnlyMode_fallsBackToAnUnsignedPlainShare() async {
        // Ultra-only mode: the enhanced create is the Ultra account's, but Share Episode's fallback stays the device's own, unsigned.
        let client = FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/plain")!))
        client.enhancedResult = .failure(ShareClientError.rejected(500))
        let result = await builder(client, signsOrdinary: false).makeEnhancedItems(for: request())
        guard case .itemsWithNotice(let items, .notEnhanced) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(urls(items), ["https://share.yourpods.app/s/plain"])
        XCTAssertEqual(client.enhancedPayloads.count, 1, "the one enhanced try")
        XCTAssertEqual(client.authenticatedCallCount, 0, "the fallback is not signed with the Ultra account")
        XCTAssertEqual(client.createCallCount, 1, "the fallback is the App Check plain share")
    }

    func test_noSession_sendsNothing_andSaysItWentOutPlain() async {
        let client = FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/plain")!))
        let result = await builder(client, token: nil).makeEnhancedItems(for: request())
        guard case .itemsWithNotice(let items, .notEnhanced) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(urls(items), ["https://share.yourpods.app/s/plain"], "the device's plain share")
        XCTAssertEqual(client.enhancedPayloads.count, 0)
        XCTAssertTrue(client.createPayloads.allSatisfy { !$0.enhanced })
    }

    func test_aPrivateFeed_sendsNothing_andSharesOnlyItsPublicPage_orIsRefused() async {
        let client = FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/plain")!))
        let result = await builder(client, credential: .present).makeEnhancedItems(for: request())
        guard case .itemsWithNotice(let items, .notEnhanced) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(urls(items), ["https://site.example.com/412"])
        XCTAssertEqual(client.enhancedPayloads.count + client.createCallCount + client.authenticatedCallCount, 0)

        let noPage = ShareRequest(kind: .episode, podcastUrl: "https://www.patreon.com/rss/show?auth=x", episodeUrl: "https://cdn.example.com/1.mp3",
                                  episodeGuid: "g", startSec: nil, episodeTitle: "E", podcastTitle: "P", episodeLink: nil)
        let refused = await builder(client).makeEnhancedItems(for: noPage)
        guard case .refusedPrivateFeed = refused.outcome else { return XCTFail("\(refused.outcome)") }
        XCTAssertEqual(client.enhancedPayloads.count, 0)
    }

    func test_theServersPrivateFeedRefusal_sharesThePublicPage_andSaysItWentOutPlain() async {
        let client = FakeShareClient(result: .success(URL(string: "https://share.yourpods.app/s/plain")!))
        client.enhancedResult = .failure(ShareClientError.privateFeed)
        let result = await builder(client).makeEnhancedItems(for: request())
        guard case .itemsWithNotice(let items, .notEnhanced) = result.outcome else { return XCTFail("\(result.outcome)") }
        XCTAssertEqual(urls(items), ["https://site.example.com/412"])
        XCTAssertEqual(client.createCallCount + client.authenticatedCallCount, 0, "a private_feed refusal is final")
    }

    func test_sendsEnhancedCreate_isFalseWhereATapCouldOnlySendAPlainLink_table() async {
        let client = FakeShareClient(result: .failure(ShareClientError.badResponse))
        let rows: [(name: String, feed: String, audio: String?, guid: String?, credential: FeedCredentialPresence, expected: Bool)] = [
            ("a public feed", "https://feeds.example.com/show.xml", "https://cdn.example.com/1.mp3", "g", .absent, true),
            ("a guid with no audio address", "https://feeds.example.com/show.xml", nil, "g", .absent, true),
            ("a stored feed login", "https://feeds.example.com/show.xml", "https://cdn.example.com/1.mp3", "g", .present, false),
            ("a feed login that could not be ruled out", "https://feeds.example.com/show.xml", "https://cdn.example.com/1.mp3", "g", .unknown, false),
            ("a paid-feed host", "https://www.patreon.com/rss/show", "https://cdn.example.com/1.mp3", "g", .absent, false),
            ("a feed address carrying a secret", "https://feeds.example.com/show.xml?token=abc", "https://cdn.example.com/1.mp3", "g", .absent, false),
            ("a CDN-signed audio address", "https://feeds.example.com/show.xml", "https://cdn.example.com/1.mp3?signature=abc", "g", .absent, false),
            ("no feed", "", "https://cdn.example.com/1.mp3", "g", .absent, false),
            ("neither an audio address nor a guid", "https://feeds.example.com/show.xml", nil, nil, .absent, false),
            ("empty audio and guid", "https://feeds.example.com/show.xml", "", "", .absent, false),
        ]
        for row in rows {
            let got = await builder(client, credential: row.credential)
                .sendsEnhancedCreate(podcastUrl: row.feed, episodeUrl: row.audio, episodeGuid: row.guid)
            XCTAssertEqual(got, row.expected, row.name)
        }
    }
}

#if os(iOS)
import UIKit

/// An Enhanced share that went out plain says so once the share sheet has completed, never before it and never after a cancelled
/// share: a system alert (VoiceOver moves to it and reads it) with one OK. Hosted as `ShareRefusalAlertTests` is.
@MainActor
final class EnhancedShareNoticeAlertTests: XCTestCase {
    private func host() throws -> (UIWindow, UIViewController, SharePresentationAnchor) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
                                  "the test host has no window scene")
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let anchor = SharePresentationAnchor()
        anchor.viewController = root
        return (window, root, anchor)
    }

    /// The top of the chain of presented controllers above `root`.
    private func top(_ root: UIViewController) -> UIViewController? {
        var top = root.presentedViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    private func waitFor(_ root: UIViewController, within seconds: TimeInterval = 5, _ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func test_theNotice_followsACompletedShare_andNeverACancelledOne() throws {
        for completed in [true, false] {
            let (window, root, anchor) = try host()
            defer {
                root.presentedViewController?.dismiss(animated: false)
                window.isHidden = true
            }
            SharePresenter.present(.itemsWithNotice([URL(string: "https://share.yourpods.app/s/x")!], .limitReached), from: anchor)

            waitFor(root) { root.presentedViewController is UIActivityViewController }
            let sheet = try XCTUnwrap(root.presentedViewController as? UIActivityViewController, "the share sheet comes first")
            let handler = try XCTUnwrap(sheet.completionWithItemsHandler, "the sheet carries the notice's completion")
            sheet.dismiss(animated: false)
            waitFor(root) { root.presentedViewController == nil }
            handler(completed ? .copyToPasteboard : nil, completed, nil, nil)
            // A cancelled share is the negative case: a second of run loop is ample for the main-queue hop a notice would take.
            waitFor(root, within: completed ? 5 : 1) { top(root) is UIAlertController }

            guard completed else {
                XCTAssertNil(top(root), "a cancelled share says nothing")
                continue
            }
            let alert = try XCTUnwrap(top(root) as? UIAlertController, "no notice after a completed share")
            XCTAssertEqual(alert.preferredStyle, .alert)
            XCTAssertEqual(alert.message, EnhancedShareNotice.limitReached.text)
            XCTAssertEqual(alert.actions.map(\.title), [String(localized: "OK")])
        }
    }

    func test_EDGE_theNotice_stillShows_whenTheShareCompletesWhileTheSheetIsLeaving() throws {
        // On a device the sheet's completion can run while its own dismissal animates; a present from a leaving controller is dropped.
        let (window, root, anchor) = try host()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        SharePresenter.present(.itemsWithNotice([URL(string: "https://share.yourpods.app/s/x")!], .notEnhanced), from: anchor)
        waitFor(root) { root.presentedViewController is UIActivityViewController }
        let sheet = try XCTUnwrap(root.presentedViewController as? UIActivityViewController)
        let handler = try XCTUnwrap(sheet.completionWithItemsHandler)
        waitFor(root) { !sheet.isBeingPresented && sheet.transitionCoordinator == nil }
        sheet.dismiss(animated: true)
        XCTAssertTrue(sheet.isBeingDismissed, "the sheet is still leaving when the share completes")
        handler(.copyToPasteboard, true, nil, nil)
        waitFor(root) { top(root) is UIAlertController }
        let alert = try XCTUnwrap(top(root) as? UIAlertController, "the notice was dropped by a present from the leaving sheet")
        XCTAssertEqual(alert.message, EnhancedShareNotice.notEnhanced.text)
    }
}
#endif
