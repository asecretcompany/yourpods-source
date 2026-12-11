import XCTest
@testable import YourPods

/// The rule behind the sheet's Chapters list, as a pure function of the two lists and the tracked inputs: which version shows, whether it is
/// Ultra's (the caveat), and whether there are two versions to switch between. The sheet itself cannot be built in a test.
@MainActor
final class EpisodeSheetChapterChoiceTests: XCTestCase {

    private static let publisher = [Chapter(startTime: 0, title: "P1"), Chapter(startTime: 60, title: "P2")]
    private static let ultra = [Chapter(startTime: 0, title: "U1"), Chapter(startTime: 30, title: "U2"), Chapter(startTime: 90, title: "U3", isHidden: true)]

    private func shown(publisher: [Chapter] = EpisodeSheetChapterChoiceTests.publisher, ultra: [Chapter] = EpisodeSheetChapterChoiceTests.ultra, choice: UltraSource? = nil, podcast: String? = nil,
                       global: String? = nil, onChoose: @escaping @MainActor (UltraSource) -> Void = { _ in })
        -> (chapters: [Chapter], isUltra: Bool, sourceSwitch: UltraSourceSwitchModel?) {
        let inputs = TranscriptSourceInputs(episodeChoice: choice, podcastOverride: podcast, global: global, ultraURL: "https://ultra.example/c.json")
        return EpisodeDetailSheet.ultraShownChapters(publisher: publisher, ultra: ultra, inputs: inputs, onChoose: onChoose)
    }

    func test_theVersionShown_followsTheResolver_andTheSwitchIsOfferedOnlyWithTwoVersions() {
        let both = (ultra: ["U1", "U2"], publisher: ["P1", "P2"])
        let rows: [(name: String, publisher: [Chapter], ultra: [Chapter], choice: UltraSource?, podcast: String?, global: String?,
                    titles: [String], isUltra: Bool, switchSelected: UltraSource?)] = [
            ("no preference: ours opens first", Self.publisher, Self.ultra, nil, nil, nil, both.ultra, true, .ultra),
            ("the global setting wants the publisher's", Self.publisher, Self.ultra, nil, nil, "publisher", both.publisher, false, .publisher),
            ("the podcast's override beats the global setting", Self.publisher, Self.ultra, nil, "publisher", "ultra", both.publisher, false, .publisher),
            ("the podcast's override wants ours over a global publisher", Self.publisher, Self.ultra, nil, "ultra", "publisher", both.ultra, true, .ultra),
            ("this episode's pick beats both", Self.publisher, Self.ultra, .publisher, "ultra", "ultra", both.publisher, false, .publisher),
            ("this episode's pick for ours beats a publisher setting", Self.publisher, Self.ultra, .ultra, "publisher", "publisher", both.ultra, true, .ultra),
            ("an unknown stored value reads as unset", Self.publisher, Self.ultra, nil, "bogus", "bogus", both.ultra, true, .ultra),
            ("`mine` is not a chapters value: it reads as unset", Self.publisher, Self.ultra, nil, "mine", "mine", both.ultra, true, .ultra),
            ("only the publisher has chapters: no switch", Self.publisher, [], nil, nil, "ultra", both.publisher, false, nil),
            ("only Ultra has chapters: no switch, whatever is set", [], Self.ultra, nil, nil, "publisher", both.ultra, true, nil),
            ("Ultra has chapters and the pick wants the publisher's, which has none", [], Self.ultra, .publisher, nil, nil, both.ultra, true, nil),
            ("neither has chapters", [], [], nil, nil, nil, [], false, nil),
        ]
        for row in rows {
            let result = shown(publisher: row.publisher, ultra: row.ultra, choice: row.choice, podcast: row.podcast, global: row.global)
            XCTAssertEqual(result.chapters.map(\.title), row.titles, row.name)
            XCTAssertEqual(result.isUltra, row.isUltra, row.name)
            XCTAssertEqual(result.sourceSwitch?.selected, row.switchSelected, row.name)
            if row.switchSelected != nil {
                XCTAssertEqual(result.sourceSwitch?.available, [.ultra, .publisher], "\(row.name): ours first, then the publisher's")
            } else {
                XCTAssertNil(result.sourceSwitch, row.name)
            }
        }
    }

    /// Hidden chapters stay in the data and out of the display, as in the players' list.
    func test_ultrasHiddenChapters_areNotShown() {
        let result = shown(ultra: Self.ultra)
        XCTAssertEqual(result.chapters.map(\.title), ["U1", "U2"])
        XCTAssertFalse(result.chapters.contains { $0.isHidden })
    }

    /// Choosing in the switch hands the pick on, and does nothing else: the sheet's closure is what writes it.
    func test_choosingInTheSwitch_handsThePickOn() throws {
        var picks: [UltraSource] = []
        let result = shown(onChoose: { picks.append($0) })
        let model = try XCTUnwrap(result.sourceSwitch)
        model.onChoose(.publisher)
        model.onChoose(.ultra)
        XCTAssertEqual(picks, [.publisher, .ultra])
    }
}
