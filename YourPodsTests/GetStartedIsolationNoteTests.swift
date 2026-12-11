import SwiftData
import XCTest
@testable import YourPods

/// The rule behind the one sentence on the "Get started" card that is a promise: "This opens a web page in your browser and
/// shares nothing from your library. Without a YourPods account, YourPods on this iPhone doesn't contact our servers on its own."
/// The note shows only when every condition holds, and any doubt hides it (the rule fails closed).
final class GetStartedIsolationNoteTests: XCTestCase {

    /// The all-clear Vault listener on an iPhone. Each table row changes one thing from here.
    private struct Case {
        var audience: GetStartedAudience = .vault
        var syncMode: GetStartedSyncMode = .vault
        var host: String? = nil
        /// Whether a followed podcast's feed is on a host of ours: nil until the card's off-main read has answered.
        var followsOurFeed: Bool? = false
        var ultraOnlyStored = false
        var firebaseSignedIn = false
        /// News from YourPods: on, the app fetches from yourpods.app, so the promise is no longer true.
        var newsOptIn = false
        var device: SyncChoiceDevice = .iPhone
        var macSweepClean = false

        func shows() -> Bool {
            GetStartedIsolationNote.shows(audience: audience, syncMode: syncMode, activeServerHost: host,
                                          followsFeedOnOurHost: followsOurFeed, ultraOnlyModeStored: ultraOnlyStored, firebaseSignedIn: firebaseSignedIn,
                                          newsFromYourPodsOptIn: newsOptIn, device: device, macSweepClean: macSweepClean)
        }
    }

    private func own(_ host: String?) -> Case { Case(audience: .ownServer, syncMode: .ownServer, host: host) }

    // MARK: - When the note shows

    func test_noteShows() {
        let table: [(name: String, input: Case, expected: Bool)] = [
            ("vault, all clear", Case(), true),
            ("vault on an iPad", Case(device: .iPad), true),
            // The Mac wording follows the Mac sweep's result: the flag, passed explicitly here, not the device, decides.
            ("vault on a Mac, sweep not clean", Case(device: .mac, macSweepClean: false), false),
            ("vault on a Mac, sweep clean", Case(device: .mac, macSweepClean: true), true),
            ("own server nc.example.org", own("nc.example.org"), true),
            ("own server, a third-party gPodder service", own("gpodder.net"), true),
            ("own server notyourpods.app (not a subdomain)", own("notyourpods.app"), true),
            ("own server yourpods.app.evil.com (not ours)", own("yourpods.app.evil.com"), true),
            ("own server on a Mac, sweep clean", Case(audience: .ownServer, syncMode: .ownServer, host: "nc.example.org",
                                                      device: .mac, macSweepClean: true), true),
            // Our own server, spelled every way a profile can spell it.
            ("own server sync.yourpods.app", own("sync.yourpods.app"), false),
            ("own server SHARE.YOURPODS.APP", own("SHARE.YOURPODS.APP"), false),
            ("own server yourpods.app", own("yourpods.app"), false),
            ("own server sync.yourpods.app. (trailing dot)", own("sync.yourpods.app."), false),
            // No host is no proof it is not ours.
            ("own server, host nil", own(nil), false),
            ("own server, host empty", own(""), false),
            ("own server, host blank", own("   "), false),
            // A vault profile has no server, but a stray host of ours still means the app may talk to us.
            ("vault with a stray host of ours", Case(host: "sync.yourpods.app"), false),
            // Everyone with a YourPods account.
            ("YourPods Sync", Case(audience: .yourPodsSync, syncMode: .yourPods), false),
            ("Pro", Case(audience: .pro, syncMode: .yourPods), false),
            ("Ultra", Case(audience: .ultra, syncMode: .vault), false),
            ("Ultra beside an own server", Case(audience: .ultra, syncMode: .ownServer, host: "nc.example.org"), false),
            // One change from the all-clear row.
            ("vault, Ultra-only account stored", Case(ultraOnlyStored: true), false),
            ("own server, Ultra-only account stored", Case(audience: .ownServer, syncMode: .ownServer, host: "nc.example.org",
                                                           ultraOnlyStored: true), false),
            ("vault, Firebase user signed in", Case(firebaseSignedIn: true), false),
            ("own server, Firebase user signed in", Case(audience: .ownServer, syncMode: .ownServer, host: "nc.example.org",
                                                         firebaseSignedIn: true), false),
            ("Mac with the sweep clean, Firebase user signed in", Case(firebaseSignedIn: true, device: .mac, macSweepClean: true), false),
            ("Mac with the sweep clean, Ultra-only account stored", Case(ultraOnlyStored: true, device: .mac, macSweepClean: true), false),
            // The audience and the sync mode come from the same profile; when they disagree nothing is known, so no promise.
            ("vault audience, own-server sync mode", Case(audience: .vault, syncMode: .ownServer), false),
            ("vault audience, YourPods sync mode", Case(audience: .vault, syncMode: .yourPods), false),
            ("own-server audience, vault sync mode", Case(audience: .ownServer, syncMode: .vault, host: "nc.example.org"), false),
            ("own-server audience, YourPods sync mode", Case(audience: .ownServer, syncMode: .yourPods, host: "nc.example.org"), false),
            // A followed feed on a host of ours: feed refresh contacts us with no action by the listener.
            ("vault, a followed feed on our host", Case(followsOurFeed: true), false),
            ("own server, a followed feed on our host", Case(audience: .ownServer, syncMode: .ownServer, host: "nc.example.org",
                                                             followsOurFeed: true), false),
            ("Mac with the sweep clean, a followed feed on our host", Case(followsOurFeed: true, device: .mac, macSweepClean: true), false),
            // News from YourPods on: the app then downloads from yourpods.app on its own.
            ("vault, News from YourPods on", Case(newsOptIn: true), false),
            ("own server, News from YourPods on", Case(audience: .ownServer, syncMode: .ownServer, host: "nc.example.org",
                                                       newsOptIn: true), false),
            ("Mac with the sweep clean, News from YourPods on", Case(newsOptIn: true, device: .mac, macSweepClean: true), false),
            // Not read yet: no proof, so no promise.
            ("vault, the followed feeds not read yet", Case(followsOurFeed: nil), false),
            ("own server, the followed feeds not read yet", Case(audience: .ownServer, syncMode: .ownServer, host: "nc.example.org",
                                                                 followsOurFeed: nil), false),
        ]
        for row in table {
            XCTAssertEqual(row.input.shows(), row.expected, row.name)
        }
    }

    /// The flag is the only gate on the Mac wording. It is true because the Mac-scoped sweep came back clean, and
    /// `test_macSweepClean_matchesTheRecordedSweep` ties it to that record. Whoever flips it must update this test in the same
    /// change. The Mac default shows the note; a Mac with the flag off (the pre-sweep state, still reachable through the parameter)
    /// does not, and every other condition still applies on a Mac.
    func test_macSweepFlag_isTrue_andTheDefaultShowsTheNoteOnAMac() {
        XCTAssertTrue(GetStartedIsolationNote.macSweepClean)
        func shows(device: SyncChoiceDevice, firebaseSignedIn: Bool = false, macSweepClean: Bool = GetStartedIsolationNote.macSweepClean) -> Bool {
            GetStartedIsolationNote.shows(audience: .vault, syncMode: .vault, activeServerHost: nil, followsFeedOnOurHost: false,
                                          ultraOnlyModeStored: false,
                                          firebaseSignedIn: firebaseSignedIn, newsFromYourPodsOptIn: false, device: device,
                                          macSweepClean: macSweepClean)
        }
        // The default argument is the constant, as the card calls it.
        XCTAssertTrue(GetStartedIsolationNote.shows(audience: .vault, syncMode: .vault, activeServerHost: nil, followsFeedOnOurHost: false,
                                                    ultraOnlyModeStored: false, firebaseSignedIn: false, newsFromYourPodsOptIn: false,
                                                    device: .mac))
        XCTAssertTrue(GetStartedIsolationNote.shows(audience: .vault, syncMode: .vault, activeServerHost: nil, followsFeedOnOurHost: false,
                                                    ultraOnlyModeStored: false, firebaseSignedIn: false, newsFromYourPodsOptIn: false,
                                                    device: .iPhone))
        XCTAssertFalse(shows(device: .mac, macSweepClean: false), "the flag off hides the Mac note")
        XCTAssertFalse(shows(device: .mac, firebaseSignedIn: true), "a signed-in Firebase user still hides it on a Mac")
    }

    // MARK: - The recorded Mac sweep

    /// The file the Mac sweep is recorded in (repo-relative).
    private static let specPath = "YourPodsTests/ContractFixtures/mac-isolation-sweep.md"
    /// The heading the Mac record sits under, as a whole line.
    private static let macHeading = "#### Isolation check \u{2014} Mac"
    /// The two forms the record's one result line takes, as whole lines.
    private static let cleanLine = "Mac sweep result: clean"
    private static let notCleanLine = "Mac sweep result: not clean (see table)"

    private enum MacSweepRecord: Equatable {
        case clean
        case notClean
        /// No usable record, with why: the heading is absent or repeated, the section holds no result line or several, or a line
        /// starting with `Mac sweep result:` is in neither form.
        case missing(String)
    }

    /// What `spec` records for the Mac sweep. Anchored twice so a stray phrase cannot answer for it: the result line must lie
    /// between the Mac heading and the next heading of level four or higher, and it must be a whole line (after trimming
    /// spaces), never a phrase inside prose, a bullet or a quotation. The `not clean` line does not match the `clean` form.
    private static func macSweepRecord(in spec: String) -> MacSweepRecord {
        let lines = spec.components(separatedBy: "\n")
        let headings = lines.indices.filter { lines[$0].trimmingCharacters(in: .whitespaces) == macHeading }
        guard headings.count == 1, let start = headings.first else {
            return .missing("the heading \"\(macHeading)\" appears \(headings.count) times, not once")
        }
        func endsSection(_ line: String) -> Bool {
            let hashes = line.prefix { $0 == "#" }
            return (1...4).contains(hashes.count) && line.dropFirst(hashes.count).first == " "
        }
        var section: [String] = []
        for line in lines[(start + 1)...] {
            if endsSection(line) { break }
            section.append(line.trimmingCharacters(in: .whitespaces))
        }
        let results = section.filter { $0.hasPrefix("Mac sweep result:") }
        guard results.count == 1, let result = results.first else {
            return .missing("the section holds \(results.count) lines starting \"Mac sweep result:\", not one")
        }
        switch result {
        case cleanLine: return .clean
        case notCleanLine: return .notClean
        default: return .missing("the result line \"\(result)\" is in neither recorded form")
        }
    }

    /// The constant and the record must say the same thing, both ways: `macSweepClean` is true only when the spec's Mac section
    /// records a clean sweep, and a clean record with the constant still false (or `not clean` with it true) fails too. The spec is
    /// found from this file's path, so a moved or missing spec throws and fails the test; it never skips.
    func test_macSweepClean_matchesTheRecordedSweep() throws {
        let url = SourceScanning.repoRoot(from: #filePath).appendingPathComponent(Self.specPath)
        let spec = try String(contentsOf: url, encoding: .utf8)
        let record = Self.macSweepRecord(in: spec)
        let expected: MacSweepRecord = GetStartedIsolationNote.macSweepClean ? .clean : .notClean
        XCTAssertEqual(record, expected,
                       "macSweepClean is \(GetStartedIsolationNote.macSweepClean); the spec's \"\(Self.macHeading)\" section must end in the matching result line")
    }

    /// The anchoring of the reader above, on small synthetic specs: only the whole result line under the Mac heading counts.
    func test_macSweepRecord_isAnchoredToTheMacHeadingAndTheWholeLine() {
        let heading = Self.macHeading
        let table: [(name: String, spec: String, expected: MacSweepRecord)] = [
            ("clean line under the heading", "\(heading)\n\ntext\n\n\(Self.cleanLine)\n", .clean),
            ("not clean line under the heading", "\(heading)\n\n\(Self.notCleanLine)\n", .notClean),
            ("result line at the end of the file, no newline", "\(heading)\n\(Self.cleanLine)", .clean),
            ("result line with trailing spaces", "\(heading)\n\(Self.cleanLine)   \n", .clean),
            ("a deeper heading inside the section does not end it", "\(heading)\n##### Not settled\n\(Self.cleanLine)\n", .clean),
            // The phrase quoted in prose is not a result line, and the real line decides.
            ("clean quoted mid-line, not clean recorded", "\(heading)\nThe line \(Self.cleanLine) is what the test reads.\n\(Self.notCleanLine)\n", .notClean),
            ("clean quoted mid-line, nothing recorded", "\(heading)\nThe line \(Self.cleanLine) is what the test reads.\n",
             .missing("the section holds 0 lines starting \"Mac sweep result:\", not one")),
            ("clean in a bullet", "\(heading)\n- \(Self.cleanLine)\n",
             .missing("the section holds 0 lines starting \"Mac sweep result:\", not one")),
            ("clean in backticks", "\(heading)\n`\(Self.cleanLine)`\n",
             .missing("the section holds 0 lines starting \"Mac sweep result:\", not one")),
            // A line elsewhere in the spec is not the record.
            ("clean line before the heading only", "\(Self.cleanLine)\n\(heading)\ntext\n",
             .missing("the section holds 0 lines starting \"Mac sweep result:\", not one")),
            ("clean line after the next heading only", "\(heading)\ntext\n### F. Easier adding\n\(Self.cleanLine)\n",
             .missing("the section holds 0 lines starting \"Mac sweep result:\", not one")),
            ("clean line before the heading, not clean under it", "\(Self.cleanLine)\n\(heading)\n\(Self.notCleanLine)\n", .notClean),
            ("a clean line under another heading, not clean under the Mac one",
             "### Other\n\(Self.cleanLine)\n\(heading)\n\(Self.notCleanLine)\n### F\n\(Self.cleanLine)\n", .notClean),
            // The record must be one line in one of two forms.
            ("two result lines", "\(heading)\n\(Self.cleanLine)\n\(Self.notCleanLine)\n",
             .missing("the section holds 2 lines starting \"Mac sweep result:\", not one")),
            ("an unknown form", "\(heading)\nMac sweep result: clean enough\n",
             .missing("the result line \"Mac sweep result: clean enough\" is in neither recorded form")),
            ("no heading", "text\n\(Self.cleanLine)\n",
             .missing("the heading \"\(heading)\" appears 0 times, not once")),
            ("the heading twice", "\(heading)\n\(Self.cleanLine)\n\(heading)\n\(Self.cleanLine)\n",
             .missing("the heading \"\(heading)\" appears 2 times, not once")),
            ("the iPhone heading is not the Mac one", "#### Isolation check\n\(Self.cleanLine)\n",
             .missing("the heading \"\(heading)\" appears 0 times, not once")),
        ]
        for row in table {
            XCTAssertEqual(Self.macSweepRecord(in: row.spec), row.expected, row.name)
        }
    }

    // MARK: - Our host

    func test_isOurHost() {
        let table: [(host: String?, expected: Bool)] = [
            (nil, false), ("", false), ("   ", false),
            ("yourpods.app", true), ("YourPods.App", true), ("sync.yourpods.app", true), ("share.yourpods.app", true),
            ("api.yourpods.app", true), ("a.b.yourpods.app", true), ("SHARE.YOURPODS.APP", true),
            ("yourpods.app.", true), ("sync.yourpods.app.", true), (" sync.yourpods.app ", true), (".yourpods.app", true),
            ("notyourpods.app", false), ("evil-yourpods.app", false), ("xyourpods.app", false), ("yourpods.application", false),
            ("yourpods.app.evil.com", false), ("yourpods.com", false), ("nc.example.org", false), ("gpodder.net", false),
            // Not a bare host: a stored address can carry a scheme, user info, a port, a path or several trailing dots, and the
            // function itself reads through all of them, so that "any doubt means no note" holds without the caller's help.
            ("sync.yourpods.app...", true), ("yourpods.app..", true),
            ("sync.yourpods.app:8443", true), ("yourpods.app:443", true),
            ("user@sync.yourpods.app", true), ("user:secret@sync.yourpods.app:8443", true),
            ("https://sync.yourpods.app", true), ("HTTPS://SYNC.YourPods.app:8443/api/2", true),
            ("http://someone:secret@share.yourpods.app./path?x=1#top", true),
            ("sync.yourpods.app/index.php/apps/gpoddersync", true), ("yourpods.app?x=1", true), ("yourpods.app#top", true),
            ("nc.example.org:8443", false), ("user@nc.example.org", false), ("https://nc.example.org:8443/yourpods.app", false),
            ("nc.example.org/yourpods.app", false), ("yourpods.app@evil.com", false), ("https://yourpods.app.evil.com:443", false),
            ("notyourpods.app:8080", false), ("[::1]:8080", false), ("https://[::1]/yourpods.app", false),
        ]
        for row in table {
            XCTAssertEqual(GetStartedIsolationNote.isOurHost(row.host), row.expected, "\(row.host ?? "nil")")
        }
    }

    /// A followed podcast's feed address read as `isOurHost` reads it: the host is what counts, never a path, a query or user info.
    func test_isOurHost_ofAFeedAddress() {
        let table: [(feed: String, expected: Bool)] = [
            ("https://feeds.yourpods.app/3reate.xml", true),
            ("https://yourpods.app/feed", true),
            ("HTTPS://CDN.YOURPODS.APP./show/feed.rss", true),
            ("http://listener:secret@share.yourpods.app:8443/private/feed?token=abc", true),
            ("feed://yourpods.app/feed", true),
            ("feed:https://x.yourpods.app/feed", true),
            ("itpc://show.yourpods.app/rss", true),
            ("https://example.com/feed.xml", false),
            ("https://feeds.example.com/yourpods.app/feed", false),
            ("https://example.com/feed?u=https://yourpods.app", false),
            ("https://yourpods.app.evil.com/feed", false),
            ("https://notyourpods.app/feed", false),
            ("https://yourpods.app@evil.com/feed", false),
        ]
        for row in table {
            XCTAssertEqual(GetStartedIsolationNote.isOurHost(row.feed), row.expected, row.feed)
        }
    }

    /// The card's off-main read: whether any of the followed podcasts (by identity) has its feed on a host of ours. Podcasts in the
    /// store that are not followed don't count; a followed podcast the read can't find gives no answer (nil), which hides the note.
    @MainActor func test_followsFeedOnOurHost_readsTheFollowedPodcastsOffMain() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let theirs = Podcast(url: "https://example.com/feed.xml", title: "Theirs")
        let ours = Podcast(url: "https://feeds.yourpods.app/3reate.xml", title: "Ours")
        container.mainContext.insert(theirs)
        container.mainContext.insert(ours)
        try container.mainContext.save()    // the read uses its own context, which sees saved rows only
        // Followed but not found by the read (not saved yet, or gone): nothing is known about its feed, so no answer.
        let unsaved = Podcast(url: "https://example.org/new.xml", title: "Unsaved")
        container.mainContext.insert(unsaved)
        let rows: [(name: String, ids: [PersistentIdentifier], expected: Bool?)] = [
            ("nothing followed", [], false),
            ("a feed elsewhere", [theirs.persistentModelID], false),
            ("a feed on our host among others", [theirs.persistentModelID, ours.persistentModelID], true),
            ("only ours", [ours.persistentModelID], true),
            ("a followed podcast the read can't find", [theirs.persistentModelID, unsaved.persistentModelID], nil),
        ]
        for row in rows {
            let found = try await GetStartedIsolationNote.followsFeedOnOurHost(row.ids, in: container)
            XCTAssertEqual(found, row.expected, row.name)
        }
    }

    /// The card feeds the rule from state its off-main read fills, keyed on the followed podcasts' identities, and reads no feed
    /// address on the main actor: `exampleRow` never touches `.url`.
    func test_theCard_readsFollowedFeedsOffMain_andFeedsTheRule() throws {
        let path = "YourPods/YourPods/Views/Home/GetStartedCard.swift"
        let raw = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        let card = String(SourceScanning.prepared(raw)).filter { !$0.isWhitespace }
        XCTAssertTrue(card.contains("@StateprivatevarfollowsFeedOnOurHost:Bool?"), "the answer is card state, unknown until read")
        XCTAssertTrue(card.contains("followsFeedOnOurHost:followsFeedOnOurHost,"), "the rule is given that state")
        XCTAssertTrue(card.contains("GetStartedIsolationNote.followsFeedOnOurHost("), "the card reads it with the off-main reader")
        XCTAssertTrue(card.contains(".task(id:followedPodcastIDs)"), "again whenever the followed podcasts change")
        XCTAssertTrue(card.contains("podcastManager.noteEpisodeSubscriptionIDs"), "the live subscriptions' identities, as the note lookups use")
        let rowStart = try XCTUnwrap(card.range(of: "privatefuncexampleRow("), "the card lost exampleRow")
        let rowEnd = try XCTUnwrap(card.range(of: "//MARK:-Actions") ?? card.range(of: "privatefunctoggleHandTick("))
        XCTAssertFalse(card[rowStart.upperBound..<rowEnd.lowerBound].contains(".url"), "no feed address is read in the body")
    }

    /// The card hands `UltraAccountResolver.host(of: settings.activeProfile?.baseUrl)` to the rule, so the pair is tested as it runs.
    @MainActor func test_isOurHost_ofAStoredServerAddress() {
        let table: [(baseUrl: String?, expected: Bool)] = [
            (SyncSetupConnector.yourPodsBaseURL, true),
            ("https://sync.yourpods.app", true),
            ("https://SYNC.YourPods.app:8443/api/2", true),
            ("sync.yourpods.app", true),
            ("http://someone:secret@share.yourpods.app/path", true),
            ("https://nc.example.org/index.php/apps/gpoddersync", false),
            ("nc.example.org", false),
            ("https://gpodder.net", false),
            ("https://yourpods.app.evil.com", false),
            (nil, false),
            ("", false),
        ]
        for row in table {
            XCTAssertEqual(GetStartedIsolationNote.isOurHost(UltraAccountResolver.host(of: row.baseUrl)), row.expected,
                           "\(row.baseUrl ?? "nil")")
        }
    }

    // MARK: - "Add Ultra later"

    /// The all-clear row: a Vault listener whose Settings plan row can still offer Ultra. Each table row changes one thing.
    private struct LaterCase {
        var audience: GetStartedAudience = .vault
        var planOffersUltra = true
        var ultraOfferDismissed = false
        var isPro = false
        var ultraPriceLoaded = true
        var ultraOnlyStored = false
        var host: String? = nil

        func shows() -> Bool {
            GetStartedIsolationNote.showsUltraLater(audience: audience, planOffersUltra: planOffersUltra,
                                                    ultraOfferDismissed: ultraOfferDismissed, isPro: isPro,
                                                    ultraPriceLoaded: ultraPriceLoaded, ultraOnlyModeStored: ultraOnlyStored,
                                                    activeServerHost: host)
        }
    }

    func test_showsUltraLater() {
        let table: [(name: String, input: LaterCase, expected: Bool)] = [
            ("vault, all clear", LaterCase(), true),
            ("own server nc.example.org, all clear", LaterCase(audience: .ownServer, host: "nc.example.org"), true),
            ("own server gpodder.net", LaterCase(audience: .ownServer, host: "gpodder.net"), true),
            // The address is read as stored: a scheme, port or path does not hide the host.
            ("own server, stored as a URL", LaterCase(audience: .ownServer, host: "https://nc.example.org:8443/index.php"), true),
            // One condition at a time: the plan row, or the plan screen's Ultra card, would not be there.
            ("Ultra offer hidden by the listener", LaterCase(ultraOfferDismissed: true), false),
            ("own server, Ultra offer hidden", LaterCase(audience: .ownServer, ultraOfferDismissed: true, host: "nc.example.org"), false),
            ("channel unknown (plan row cannot offer Ultra)", LaterCase(planOffersUltra: false), false),
            ("own server, channel unknown", LaterCase(audience: .ownServer, planOffersUltra: false, host: "nc.example.org"), false),
            ("channel unknown and offer hidden", LaterCase(planOffersUltra: false, ultraOfferDismissed: true), false),
            ("Pro (plan row hidden)", LaterCase(isPro: true), false),
            ("own server, Pro", LaterCase(audience: .ownServer, isPro: true, host: "nc.example.org"), false),
            ("Ultra price not loaded (no Ultra card)", LaterCase(ultraPriceLoaded: false), false),
            ("own server, Ultra price not loaded", LaterCase(audience: .ownServer, ultraPriceLoaded: false, host: "nc.example.org"), false),
            ("Ultra-only account already stored", LaterCase(ultraOnlyStored: true), false),
            ("own server, Ultra-only account already stored", LaterCase(audience: .ownServer, ultraOnlyStored: true, host: "nc.example.org"), false),
            // An own server on our host is offered Move only, so "beside your own sync" would be untrue.
            ("own server sync.yourpods.app", LaterCase(audience: .ownServer, host: "sync.yourpods.app"), false),
            ("own server SHARE.YOURPODS.APP", LaterCase(audience: .ownServer, host: "SHARE.YOURPODS.APP"), false),
            ("own server stored as https://sync.yourpods.app/api/2", LaterCase(audience: .ownServer, host: "https://sync.yourpods.app/api/2"), false),
            ("own server sync.yourpods.app.", LaterCase(audience: .ownServer, host: "sync.yourpods.app."), false),
            // A nil host is not excluded by the Ultra choice, so Ultra can still be added beside that sync.
            ("own server, host nil", LaterCase(audience: .ownServer, host: nil), true),
            // Vault has no sync to keep: the host plays no part (the isolation note is what a stray host of ours hides).
            ("vault with a stray host of ours", LaterCase(host: "sync.yourpods.app"), true),
            // Everyone else has an account (or already Ultra), so there is nothing to add "later".
            ("YourPods Sync", LaterCase(audience: .yourPodsSync), false),
            ("Pro audience", LaterCase(audience: .pro), false),
            ("Ultra audience", LaterCase(audience: .ultra), false),
        ]
        for row in table {
            XCTAssertEqual(row.input.shows(), row.expected, row.name)
        }
    }
}
