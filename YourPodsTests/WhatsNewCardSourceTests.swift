import XCTest
@testable import YourPods

/// How the What's New card is placed and how it draws the files' text.
final class WhatsNewCardSourceTests: XCTestCase {

    private static let card = "YourPods/YourPods/Views/Home/WhatsNewCard.swift"

    private func masked(_ path: String) throws -> [Character] {
        SourceScanning.masked(try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8))
    }

    /// Text from yourpods.app is drawn as literal text: every `Text(` in the card is `Text(verbatim:` (a file's string) or one of
    /// `WhatsNewCopy`'s (the app's own words), so a title of `**bold**` or `[x](https://…)` is never read as Markdown or a link.
    /// Nothing builds an `AttributedString` or a `LocalizedStringKey`.
    func test_fileStrings_areLiteralText() throws {
        let text = try masked(Self.card)
        let compact = text.filter { !$0.isWhitespace }
        let calls = SourceScanning.indices(of: "Text(", in: compact).filter { $0 == 0 || !SourceScanning.isIdentifier(compact[$0 - 1]) }
        XCTAssertFalse(calls.isEmpty)
        for index in calls {
            let rest = String(compact[(index + 5)...].prefix(14))
            XCTAssertTrue(rest.hasPrefix("verbatim:") || rest.hasPrefix("WhatsNewCopy."), "Text(\(rest)… in WhatsNewCard")
        }
        let source = String(compact)
        for banned in ["AttributedString(", "LocalizedStringKey(", "markdown"] {
            XCTAssertFalse(source.contains(banned), banned)
        }
        XCTAssertFalse(source.contains("Button(item.") || source.contains("Button(highlight."), "a file string as a button title")
    }

    /// Links come only from the display types (`WhatsNewCardState`), and an in-app link is routed, never handed to `openURL`.
    func test_links_comeFromTheDisplayTypes_andInAppLinksAreRouted() throws {
        let source = String(try masked(Self.card).filter { !$0.isWhitespace })
        XCTAssertTrue(source.contains("WhatsNewCardState.resolve("))
        XCTAssertFalse(source.contains("AnnouncementLinkPolicy"), "no link decided in the view")
        XCTAssertFalse(source.contains(".url"), "no raw url read from a file")
        XCTAssertTrue(source.contains("DeepLinkParser.parse("))
        XCTAssertTrue(source.contains("router.isUltraEnabled={hasUltra}"))
        XCTAssertTrue(source.contains("navigationState.applyClosingModal(awaitrouter.resolve(link))"))
        XCTAssertEqual(source.components(separatedBy: "openURL(").count - 1, 2, "Full Release Notes and Read More, both https pages")
    }

    /// The card reads the clock where `WhatsNewCardState.refreshesClock(on:)` says: on appearance, on a news change and on a scene
    /// phase change (which the state turns into "became active" or "left active"), and nowhere else.
    func test_theClock_isReadOnlyWhereTheStateSays() throws {
        let source = String(try masked(Self.card).filter { !$0.isWhitespace })
        XCTAssertTrue(source.contains("@Environment(\\.scenePhase)privatevarscenePhase"))
        XCTAssertTrue(source.contains(".onAppear{readClock(.appeared)}"))
        XCTAssertTrue(source.contains(".onChange(of:store?.news){readClock(.newsChanged)}"))
        XCTAssertTrue(source.contains(".onChange(of:scenePhase){_,phaseinreadClock(phase==.active?.sceneBecameActive:.sceneLeftActive)}"))
        XCTAssertTrue(source.contains("guardWhatsNewCardState.refreshesClock(on:event)else{return}"))
        XCTAssertTrue(source.contains("@Stateprivatevarnow=Date()"))
        XCTAssertEqual(source.components(separatedBy: "now=Date()").count - 1, 2, "the clock is read in one place besides its first value")
    }

    /// The card sits right after Get Started and before the user's sections, takes no arguments, and HomeView reads nothing for it.
    func test_homePlacesTheCardBareAfterGetStarted() throws {
        let home = String(try masked("YourPods/YourPods/Views/HomeView.swift").filter { !$0.isWhitespace })
        XCTAssertTrue(home.contains("GetStartedCard()WhatsNewCard()ForEach(HomeSectionResolver.sections("), "placement")
        for read in ["showWhatsNewOnHome", "whatsNewLastSeenVersion", "newsDismissedIDs", "announcementStore"] {
            XCTAssertFalse(home.contains(read), "HomeView reads \(read)")
        }
        XCTAssertFalse(HomeSectionType.allCases.map(\.rawValue).contains { $0.lowercased().contains("whatsnew") }, "not a Home section")
    }
}
