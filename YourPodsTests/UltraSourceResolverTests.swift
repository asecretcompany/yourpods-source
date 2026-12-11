import XCTest
@testable import YourPods

/// `UltraSourceResolver`: the one rule that picks an episode's transcript or chapters source. It is a
/// row-for-row port of the web app's `ultraSource.ts` and its test.
///
/// Pure functions of their arguments: no store, defaults, clock or files. The file names no writer on
/// purpose, so `YourPodsMacTests` could compile it.
///
/// Every expected value below is written out as a literal. None is computed with the rule the resolver
/// implements, so the table is an oracle that does not share the code's mistakes.
final class UltraSourceResolverTests: XCTestCase {

    private static let both = UltraSourceAvailability(ultra: true, publisher: true)
    private static let all = UltraSourceAvailability(ultra: true, publisher: true, mine: true)

    // MARK: - value(_:kind:)

    func test_value_readsTheThreeValuesForTheTranscript_andMineIsUnsetForChapters() {
        let rows: [(raw: String?, kind: UltraSourceKind, expected: UltraSource?, why: String)] = [
            // web: 'reads the three values this build knows'
            ("ultra", .transcript, .ultra, "ultra is a transcript value"),
            ("publisher", .transcript, .publisher, "publisher is a transcript value"),
            ("mine", .transcript, .mine, "mine is a transcript value"),
            // web: 'reads mine for the transcript only'
            ("ultra", .chapters, .ultra, "ultra is a chapters value"),
            ("publisher", .chapters, .publisher, "publisher is a chapters value"),
            ("mine", .chapters, nil, "a device makes no chapters, so a chapters mine is a value the key does not know"),
            // web: 'reads %j as not set' (the string-typed ones; Swift takes a String?)
            (nil, .transcript, nil, "nil is not set"),
            ("", .transcript, nil, "the empty string is not set"),
            ("Ultra", .transcript, nil, "a value is matched exactly: a capital is not ultra"),
            ("both", .transcript, nil, "an unknown value is not set"),
            ("device", .transcript, nil, "an unknown value is not set"),
            // the same unknown values read as unset for chapters too
            (nil, .chapters, nil, "nil is not set"),
            ("", .chapters, nil, "the empty string is not set"),
            ("Ultra", .chapters, nil, "a capital is not ultra"),
            ("both", .chapters, nil, "an unknown value is not set"),
            ("device", .chapters, nil, "an unknown value is not set"),
        ]
        for row in rows {
            XCTAssertEqual(UltraSourceResolver.value(row.raw, kind: row.kind), row.expected,
                           "\(String(describing: row.raw)) / \(row.kind): \(row.why)")
        }
    }

    func test_ultraSource_rawValuesAreTheWireValues_inTheFallbackOrder() {
        XCTAssertEqual(UltraSource.allCases.map(\.rawValue), ["ultra", "publisher", "mine"])
    }

    // MARK: - resolve: precedence (web: "resolveUltraSource, in order")

    func test_resolve_followsThePrecedence_switchThenPodcastThenGlobalThenUltra() {
        let rows: [(episodeChoice: UltraSource?, podcast: String?, global: String?, expected: UltraSource, why: String)] = [
            // web 1: 'the switch flipped on that episode wins over everything'
            (.publisher, "ultra", "ultra", .publisher, "1. the switch beats a podcast and a global that both say ultra"),
            (.ultra, "publisher", "publisher", .ultra, "1. the switch beats a podcast and a global that both say publisher"),
            // web 2: "then the podcast's override"
            (nil, "publisher", "ultra", .publisher, "2. the podcast beats the global (publisher over ultra)"),
            (nil, "ultra", "publisher", .ultra, "2. the podcast beats the global (ultra over publisher)"),
            // web 3: 'then the global setting'
            (nil, nil, "publisher", .publisher, "3. the global applies when nothing is above it"),
            // web 4: 'then ultra'
            (nil, nil, nil, .ultra, "4. ultra when nothing is set"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: row.episodeChoice,
                                            podcastOverride: row.podcast, global: row.global, has: Self.both),
                row.expected, row.why)
            XCTAssertEqual(
                UltraSourceResolver.wanted(kind: .transcript, episodeChoice: row.episodeChoice,
                                           podcastOverride: row.podcast, global: row.global),
                row.expected, "wanted: \(row.why)")
        }
    }

    // MARK: - resolve: the wanted version does not exist

    func test_resolve_opensTheOtherVersion_whenTheChosenOneDoesNotExist() {
        let rows: [(episodeChoice: UltraSource?, podcast: String?, global: String?, ultra: Bool, publisher: Bool,
                    expected: UltraSource, why: String)] = [
            (.ultra, nil, nil, false, true, .publisher, "the switch wants ultra, there is none"),
            (nil, "publisher", nil, true, false, .ultra, "the podcast wants publisher, there is none"),
            (nil, nil, "publisher", true, false, .ultra, "the global wants publisher, there is none"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: row.episodeChoice,
                                            podcastOverride: row.podcast, global: row.global,
                                            has: UltraSourceAvailability(ultra: row.ultra, publisher: row.publisher)),
                row.expected, row.why)
        }
    }

    func test_resolve_isNil_whenNothingExists() {
        // web: 'is null when neither version exists' (no mine given)
        XCTAssertNil(UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: nil, global: nil,
                                                 has: UltraSourceAvailability(ultra: false, publisher: false)),
                     "neither version exists, and mine was not given")
        // web: 'is null when nothing exists, mine included'
        XCTAssertNil(UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: nil, global: "mine",
                                                 has: UltraSourceAvailability(ultra: false, publisher: false, mine: false)),
                     "nothing exists, mine included")
    }

    // MARK: - resolve: a value this build does not recognise

    func test_resolve_skipsAValueItDoesNotRecognise_atEitherLevel() {
        let rows: [(podcast: String?, global: String?, expected: UltraSource, why: String)] = [
            // web: 'skips a value it does not recognise, at either level'
            ("both", "publisher", .publisher, "a podcast override this build does not know means: use the global"),
            (nil, "both", .ultra, "a global this build does not know means: the default"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: row.podcast,
                                            global: row.global, has: Self.both),
                row.expected, row.why)
        }
    }

    // MARK: - resolve: mine (web: "resolveUltraSource — mine")

    func test_resolve_mine_opensWhenWantedAndPresent_atEveryLevel() {
        let rows: [(episodeChoice: UltraSource?, podcast: String?, global: String?, why: String)] = [
            (.mine, nil, nil, "the switch"),
            (nil, "mine", "ultra", "the podcast, over a global that says ultra"),
            (nil, nil, "mine", "the global"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: row.episodeChoice,
                                            podcastOverride: row.podcast, global: row.global, has: Self.all),
                .mine, row.why)
        }
    }

    func test_resolve_mine_fallsFromAMissingMine_toUltraThenToPublisher() {
        let rows: [(has: UltraSourceAvailability, expected: UltraSource, why: String)] = [
            (UltraSourceAvailability(ultra: true, publisher: true, mine: false), .ultra, "ultra exists: ultra first"),
            (UltraSourceAvailability(ultra: false, publisher: true, mine: false), .publisher, "only publisher exists"),
            (UltraSourceAvailability(ultra: false, publisher: true), .publisher, "mine left out reads as false"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: nil, global: "mine",
                                            has: row.has),
                row.expected, row.why)
        }
    }

    func test_resolve_mine_podcastsMissingMineFallsToUltra_notToTheGlobalSetting() {
        // A missing wanted version falls along the fixed order, not to the level below it.
        XCTAssertEqual(
            UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: "mine", global: "publisher",
                                        has: UltraSourceAvailability(ultra: true, publisher: true, mine: false)),
            .ultra, "the podcast wants mine and has none: ultra, not the global's publisher")
    }

    func test_resolve_mine_oneOffMissingMineFallsToUltra_notToTheGlobalSetting() {
        XCTAssertEqual(
            UltraSourceResolver.resolve(kind: .transcript, episodeChoice: .mine, podcastOverride: nil, global: "publisher",
                                        has: UltraSourceAvailability(ultra: true, publisher: true, mine: false)),
            .ultra, "the switch wants mine and there is none: ultra, not the global's publisher")
    }

    func test_resolve_mine_podcastsMineIsWantedForTheTranscript_andAbsentForChapters() {
        // The same stored values: the transcript wants mine and falls along the fixed order (to ultra);
        // for chapters mine reads as unset, so the global (publisher) applies.
        let noMine = UltraSourceAvailability(ultra: true, publisher: true, mine: false)
        XCTAssertEqual(
            UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: "mine", global: "publisher",
                                        has: noMine),
            .ultra, "transcript: the podcast's mine is wanted, missing, and falls to ultra")
        XCTAssertEqual(
            UltraSourceResolver.resolve(kind: .chapters, episodeChoice: nil, podcastOverride: "mine", global: "publisher",
                                        has: noMine),
            .publisher, "chapters: the podcast's mine reads as unset, so the global applies")
    }

    func test_resolve_mine_isTheLastResort_whenNeitherUltraNorPublisherExists() {
        let onlyMine = UltraSourceAvailability(ultra: false, publisher: false, mine: true)
        XCTAssertEqual(
            UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: nil, global: nil, has: onlyMine),
            .mine, "nothing is set, only mine exists")
        XCTAssertEqual(
            UltraSourceResolver.resolve(kind: .transcript, episodeChoice: .publisher, podcastOverride: nil, global: nil,
                                        has: onlyMine),
            .mine, "the switch wants publisher, only mine exists")
    }

    // MARK: - resolve: chapters never have a mine (Swift-side pin; the web leaves it to its callers)

    func test_resolve_chapters_treatMineAsAbsent_whetherChosenOrPresent() {
        let rows: [(episodeChoice: UltraSource?, podcast: String?, global: String?, has: UltraSourceAvailability,
                    expected: UltraSource?, why: String)] = [
            (.mine, nil, nil, Self.all, .ultra, "a one-off mine for chapters falls to ultra even though has.mine is true"),
            (.mine, nil, nil, UltraSourceAvailability(ultra: false, publisher: true, mine: true), .publisher,
             "a one-off mine for chapters falls to publisher when ultra is missing"),
            (nil, "mine", "publisher", Self.all, .publisher, "the podcast's mine reads as unset, so the global applies"),
            (nil, nil, "mine", Self.all, .ultra, "the global's mine reads as unset, so the default applies"),
            (nil, nil, nil, UltraSourceAvailability(ultra: false, publisher: false, mine: true), nil,
             "only mine exists: for chapters that is nothing"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .chapters, episodeChoice: row.episodeChoice,
                                            podcastOverride: row.podcast, global: row.global, has: row.has),
                row.expected, row.why)
        }
    }

    // MARK: - resolve: the fixed fallback order (every expectation is a literal)

    /// The seven non-empty `(ultra, publisher, mine)` sets times the four wanted values (`nil` is "nothing set",
    /// which wants ultra). Each row is written out by hand: the wanted source when the set has it, otherwise
    /// the first of ultra, publisher, mine that the set has.
    func test_resolve_fallbackOrder_forEveryNonEmptyAvailabilitySet() {
        typealias Row = (ultra: Bool, publisher: Bool, mine: Bool, wanted: UltraSource?, expected: UltraSource)
        let rows: [Row] = [
            // ultra only
            (true, false, false, nil, .ultra),
            (true, false, false, .ultra, .ultra),
            (true, false, false, .publisher, .ultra),
            (true, false, false, .mine, .ultra),
            // publisher only
            (false, true, false, nil, .publisher),
            (false, true, false, .ultra, .publisher),
            (false, true, false, .publisher, .publisher),
            (false, true, false, .mine, .publisher),
            // mine only
            (false, false, true, nil, .mine),
            (false, false, true, .ultra, .mine),
            (false, false, true, .publisher, .mine),
            (false, false, true, .mine, .mine),
            // ultra and publisher
            (true, true, false, nil, .ultra),
            (true, true, false, .ultra, .ultra),
            (true, true, false, .publisher, .publisher),
            (true, true, false, .mine, .ultra),
            // ultra and mine
            (true, false, true, nil, .ultra),
            (true, false, true, .ultra, .ultra),
            (true, false, true, .publisher, .ultra),
            (true, false, true, .mine, .mine),
            // publisher and mine
            (false, true, true, nil, .publisher),
            (false, true, true, .ultra, .publisher),
            (false, true, true, .publisher, .publisher),
            (false, true, true, .mine, .mine),
            // all three
            (true, true, true, nil, .ultra),
            (true, true, true, .ultra, .ultra),
            (true, true, true, .publisher, .publisher),
            (true, true, true, .mine, .mine),
        ]
        XCTAssertEqual(rows.count, 28, "seven non-empty sets times four wanted values")

        for (index, row) in rows.enumerated() {
            let has = UltraSourceAvailability(ultra: row.ultra, publisher: row.publisher, mine: row.mine)
            let label = "row \(index): ultra=\(row.ultra) publisher=\(row.publisher) mine=\(row.mine) wanted=\(String(describing: row.wanted))"
            // The wanted source arrives by each of the three levels in turn; the fallback is the same.
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: row.wanted, podcastOverride: nil, global: nil, has: has),
                row.expected, "\(label), as the one-off switch")
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: row.wanted?.rawValue, global: nil, has: has),
                row.expected, "\(label), as the podcast override")
            XCTAssertEqual(
                UltraSourceResolver.resolve(kind: .transcript, episodeChoice: nil, podcastOverride: nil, global: row.wanted?.rawValue, has: has),
                row.expected, "\(label), as the global setting")
        }
    }

    // MARK: - available

    func test_available_listsInTheFixedOrder() {
        let transcript: [(has: UltraSourceAvailability, expected: [UltraSource], why: String)] = [
            // web: 'lists what exists in the fallback order, which is the order the picker shows'
            (Self.all, [.ultra, .publisher, .mine], "all three"),
            (UltraSourceAvailability(ultra: false, publisher: true, mine: true), [.publisher, .mine], "publisher and mine"),
            (UltraSourceAvailability(ultra: true, publisher: false), [.ultra], "ultra alone, mine left out"),
            (UltraSourceAvailability(ultra: false, publisher: false), [], "nothing"),
            // the rest of the non-empty sets
            (UltraSourceAvailability(ultra: false, publisher: true, mine: false), [.publisher], "publisher alone"),
            (UltraSourceAvailability(ultra: false, publisher: false, mine: true), [.mine], "mine alone"),
            (UltraSourceAvailability(ultra: true, publisher: true, mine: false), [.ultra, .publisher], "ultra and publisher"),
            (UltraSourceAvailability(ultra: true, publisher: false, mine: true), [.ultra, .mine], "ultra and mine"),
        ]
        for row in transcript {
            XCTAssertEqual(UltraSourceResolver.available(row.has, kind: .transcript), row.expected, "transcript: \(row.why)")
        }

        let chapters: [(has: UltraSourceAvailability, expected: [UltraSource], why: String)] = [
            (Self.all, [.ultra, .publisher], "all three: chapters drop mine"),
            (UltraSourceAvailability(ultra: false, publisher: true, mine: true), [.publisher], "publisher and mine: mine drops"),
            (UltraSourceAvailability(ultra: true, publisher: false, mine: true), [.ultra], "ultra and mine: mine drops"),
            (UltraSourceAvailability(ultra: false, publisher: false, mine: true), [], "mine alone is nothing"),
            (UltraSourceAvailability(ultra: true, publisher: true), [.ultra, .publisher], "ultra and publisher"),
            (UltraSourceAvailability(ultra: false, publisher: false), [], "nothing"),
        ]
        for row in chapters {
            XCTAssertEqual(UltraSourceResolver.available(row.has, kind: .chapters), row.expected, "chapters: \(row.why)")
        }
    }

    func test_availability_mineDefaultsToFalse() {
        XCTAssertEqual(UltraSourceAvailability(ultra: true, publisher: true),
                       UltraSourceAvailability(ultra: true, publisher: true, mine: false))
    }

    // MARK: - publisherHasChapters

    func test_publisherHasChapters_urlInlineOrTimestamps_andNotABareDescription() {
        let rows: [(url: String?, json: String?, description: String?, expected: Bool, why: String)] = [
            // web: 'is true for a chapters file, inline chapters, or timestamps in the description'
            ("https://example.com/chapters.json", nil, nil, true, "a chapters file"),
            (nil, #"[{"startTime":0,"title":"Intro"}]"#, nil, true, "inline chapters"),
            (nil, nil, "00:00 Intro\n12:00 The interview", true, "timestamps in the description"),
            // web: 'is false for a description with no timestamps, and for nothing at all'
            (nil, nil, "A conversation about fusion.", false, "a bare description is not chapters"),
            (nil, nil, "", false, "an empty description"),
            (nil, nil, nil, false, "nothing at all"),
            // the web's falsy empty string, on all three inputs
            ("", "", "", false, "empty strings are not set"),
            ("", nil, "A conversation about fusion.", false, "an empty chapters address does not count"),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraSourceResolver.publisherHasChapters(chaptersUrl: row.url, chaptersJSON: row.json, description: row.description),
                row.expected, row.why)
        }
    }
}
