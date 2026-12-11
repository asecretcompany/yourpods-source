// YourPodsTests/ImportStringsTests.swift
import XCTest
@testable import YourPods

/// The import's copy in English, read through the real catalog (plurals included).
final class ImportStringsTests: XCTestCase {

    func test_counts_usePluralRules() {
        XCTAssertEqual(ImportStrings.addButton(count: 1), "Add 1 Podcast")
        XCTAssertEqual(ImportStrings.addButton(count: 137), "Add 137 Podcasts")
        XCTAssertEqual(ImportStrings.reviewHeader(count: 1, origin: .file(name: "overcast.opml")), "1 podcast in overcast.opml")
        XCTAssertEqual(ImportStrings.reviewHeader(count: 142, origin: .file(name: "overcast.opml")), "142 podcasts in overcast.opml")
        XCTAssertEqual(ImportStrings.reviewHeader(count: 3, origin: .link), "3 podcasts from your links")
        XCTAssertEqual(ImportStrings.reviewHeader(count: 3, origin: .shortcut), "3 podcasts from Apple Podcasts")
        XCTAssertEqual(ImportStrings.recovered(count: 140), "Part of this file was damaged. We recovered 140 podcasts.")
        XCTAssertEqual(ImportStrings.finished(added: 1, cantAdd: 0), "Added 1 podcast")
        XCTAssertEqual(ImportStrings.finished(added: 132, cantAdd: 5), "Added 132 podcasts · 5 can't be added")
        XCTAssertEqual(ImportStrings.checking(checked: 37, total: 142), "Checking podcasts… 37 of 142")
        XCTAssertEqual(ImportStrings.adding(added: 84, total: 137), "Adding podcasts · 84 of 137")
    }

    /// One register. The user never reads "feed" or "OPML", except the menu name other apps really use.
    func test_userCopy_neverSaysFeed_andSaysOPMLOnlyAsAnotherAppsMenuName() {
        let copy = ImportStrings.allStaticCopyForTests
        for text in copy {
            XCTAssertFalse(text.lowercased().contains("feed"), text)
        }
        XCTAssertEqual(copy.filter { $0.contains("OPML") }, [ImportStrings.fileHelpOther])
    }

    /// Pocket Casts' real menu is "Import / Export". Both what the app says and what the catalog holds for English say so.
    func test_pocketCastsHelp_namesTheMenuAsPocketCastsShowsIt() throws {
        let catalog = LocalizationCatalogFixture.strings(in: try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings"))
        let entry = try XCTUnwrap(catalog["import.source.help.pocketCasts"] as? [String: Any])
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        let english = try XCTUnwrap(localizations["en"] as? [String: Any])
        let unit = try XCTUnwrap(english["stringUnit"] as? [String: Any])
        let catalogValue = try XCTUnwrap(unit["value"] as? String)
        for text in [catalogValue, ImportStrings.fileHelpPocketCasts] {
            XCTAssertTrue(text.contains("Import / Export"), text)
            XCTAssertFalse(text.contains("Import & Export"), text)
        }
    }

    func test_problems_eachHaveOneReasonAndOneAction() {
        let problems: [ImportProblem] = [.needsPassword, .unreachable, .notFound, .notAPodcast,
                                         .unsupportedLink(.spotify), .unsupportedLink(.shortLink)]
        for problem in problems {
            XCTAssertFalse(ImportStrings.reason(problem).isEmpty)
            XCTAssertFalse(ImportStrings.groupTitle(problem).isEmpty)
        }
        XCTAssertEqual(ImportStrings.action(.needsPassword), "Enter Password")
        XCTAssertEqual(ImportStrings.action(.unreachable), "Try Again")
        XCTAssertEqual(ImportStrings.action(.notFound), "Search for It")
        XCTAssertEqual(ImportStrings.action(.unsupportedLink(.spotify)), "Search for It")
    }

    /// An Apple show Apple couldn't name is never "id1234567", and Search opens empty.
    func test_attentionTitle_appleShowWithNoName_isPlainLanguage() {
        let unnamed = ImportCandidate(appleID: 1234567, origin: .link)
        XCTAssertEqual(ImportStrings.title(for: unnamed), "A podcast from Apple Podcasts we couldn't identify")
        XCTAssertNil(ImportStrings.searchQuery(for: unnamed))

        let named = ImportCandidate(appleID: 7, title: "Hard Fork", origin: .link)
        XCTAssertEqual(ImportStrings.title(for: named), "Hard Fork")
        XCTAssertEqual(ImportStrings.searchQuery(for: named), "Hard Fork")

        let spotify = ImportCandidate(title: "https://open.spotify.com/show/x", origin: .link, problem: .unsupportedLink(.spotify))
        XCTAssertNil(ImportStrings.searchQuery(for: spotify), "never search for a link")
    }

    /// Final review m13: only a title that is an address is "a link". A real show called "HTTP 203" is searched for by name.
    func test_searchQuery_refusesOnlyATitleThatIsAnAddress() {
        let cases: [(title: String, query: String?)] = [
            ("Hard Fork", "Hard Fork"),
            ("HTTP 203", "HTTP 203"),
            ("Httpster Radio", "Httpster Radio"),
            ("https is for secrets", "https is for secrets"),
            ("http://example.com/feed", nil),
            ("https://open.spotify.com/show/x", nil),
            ("HTTPS://Example.com/Show", nil),
            ("  https://pca.st/abcd  ", nil),
            ("", nil),
        ]
        for c in cases {
            XCTAssertEqual(ImportStrings.searchQuery(for: ImportCandidate(title: c.title, origin: .link)), c.query, c.title)
        }
    }

    func test_fileProblems_sayWhatHappened() {
        XCTAssertEqual(ImportStrings.fileProblem(.noPodcasts, origin: .file(name: "x.opml")), "No podcasts in this file.")
        XCTAssertEqual(ImportStrings.fileProblem(.noPodcasts, origin: .link), "No podcast links found. Paste links that start with https://.")
        XCTAssertEqual(ImportStrings.fileProblem(.notOPML, origin: .file(name: "x.html")),
                       "This file isn't a list of podcasts. Export one from your old app and try again.")
    }

    func test_rowLabel_saysTitlePublisherAndFolder_whateverIsKnown() {
        let cases: [(String?, String?, String)] = [
            ("Ann", "Tech", "Alpha, by Ann, in Tech"),
            ("Ann", nil, "Alpha, by Ann"),
            (nil, "Tech", "Alpha, in Tech"),
            (nil, nil, "Alpha"),
            ("  ", nil, "Alpha"),
        ]
        for (publisher, folder, expected) in cases {
            XCTAssertEqual(ImportAccessibility.rowLabel(title: "Alpha", publisher: publisher, folder: folder), expected)
        }
    }

    func test_rowValue_namesTheState() {
        let candidate = ImportCandidate(feedURL: "https://a.example.com/feed", origin: .link)
        let cases: [(ImportRowStatus, Bool, String)] = [
            (.ready, true, "Selected"), (.ready, false, "Not selected"), (.checking, true, "Checking"),
            (.inLibrary, false, "In library"), (.failed(.notFound), false, "Can't add"),
        ]
        for (status, selected, expected) in cases {
            XCTAssertEqual(ImportAccessibility.rowValue(ImportRow(id: UUID(), candidate: candidate, status: status, isSelected: selected)), expected)
        }
    }

    func test_folderHeader_andAnnouncements() {
        XCTAssertEqual(ImportAccessibility.folderHeaderLabel(name: "Tech", count: 12, selected: 10), "Tech, 12 podcasts, 10 selected")
        XCTAssertEqual(ImportAccessibility.bannerAdding(added: 84, total: 137), "Adding podcasts, 84 of 137")
        XCTAssertEqual(ImportAccessibility.announcement(.checkingFinished(ready: 140, cantAdd: 2)),
                       "140 podcasts ready to add. 2 can't be added")
        XCTAssertEqual(ImportAccessibility.announcement(.checkingFinished(ready: 1, cantAdd: 0)), "1 podcast ready to add")
        XCTAssertEqual(ImportAccessibility.announcement(.queueFinished(added: 132, cantAdd: 5)), "Added 132 podcasts. 5 can't be added")
        XCTAssertEqual(ImportAccessibility.attentionRowLabel(title: "Daily", problem: .needsPassword), "Daily, Needs a password.")
    }
}
