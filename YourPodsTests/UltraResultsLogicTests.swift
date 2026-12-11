import XCTest
@testable import YourPods

/// The pure decisions of the results in the episode sheet: which tabs exist, how a topic's
/// meta line reads, which topic a moment can offer, what the All tab says where the topics would be, what a row's play
/// control shows and does, and the one-line rules of the re-read and the VoiceOver adjust.
///
/// No store, no manager, no defaults and no files: functions of their arguments. The file names no writer.
final class UltraResultsLogicTests: XCTestCase {

    // MARK: Fixtures

    private func moment(_ id: String = "ultra-moment:m", topicId: String? = nil) -> UltraMoment {
        UltraMoment(id: id, startSec: 10, endSec: 70, title: "A moment", quote: nil, topicId: topicId, played: false)
    }

    private func topic(_ id: String, parts: [(Int, Int)] = [(0, 60)]) -> UltraTopic {
        UltraTopic(id: id, title: "A topic", summary: nil, parts: parts.map { UltraPart(startSec: $0.0, endSec: $0.1) },
                   totalSec: nil, played: false)
    }

    private func state(_ state: UltraState) -> UltraEpisodeState {
        UltraEpisodeState(guid: "g", enclosureUrl: nil, state: state, stage: nil, delayed: nil, estimatedCredits: nil,
                          reason: nil, generation: nil, language: nil, measuredDurationSec: nil, contentLength: nil,
                          summary: nil, keyPoints: nil, moments: nil, transcriptUrl: nil, chaptersUrl: nil,
                          charged: nil, cacheHit: nil)
    }

    private func request(_ state: UltraState) -> UltraRequest {
        UltraRequest(id: "r", feedUrl: "https://feeds.example.com/show.xml", guid: "g", enclosureUrl: nil, title: nil,
                     state: state, stage: nil, delayed: nil, reason: nil, source: nil, createdAt: nil, settledAt: nil,
                     charged: nil, cacheHit: nil)
    }

    // MARK: - The tabs (web UltraEpisodeTabs)

    func test_tabs_followTheContent_inOrder() {
        let rows: [(topics: Int, moments: Int, notes: Bool, expected: [UltraResultsTab], why: String)] = [
            (0, 0, false, [.all, .summary], "nothing but the always-there tabs"),
            (0, 0, true, [.all, .summary, .notes], "notes only"),
            (1, 0, false, [.all, .summary, .topics], "one topic draws the Topics tab"),
            (5, 0, false, [.all, .summary, .topics], "more topics, still one tab"),
            (0, 1, false, [.all, .summary, .moments], "one moment draws the Moments tab"),
            (0, 4, true, [.all, .summary, .moments, .notes], "moments and notes"),
            (2, 3, false, [.all, .summary, .topics, .moments], "Topics comes before Moments"),
            (1, 1, true, [.all, .summary, .topics, .moments, .notes], "every tab, in the web's order"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.tabs(topics: row.topics, moments: row.moments, hasNotes: row.notes),
                           row.expected, row.why)
        }
    }

    func test_tabs_neverDrawATopicsTabForAnEmptyList_orANegativeCount() {
        XCTAssertEqual(UltraResultsLayout.tabs(topics: 0, moments: 2, hasNotes: true), [.all, .summary, .moments, .notes])
        XCTAssertEqual(UltraResultsLayout.tabs(topics: -1, moments: -1, hasNotes: false), [.all, .summary],
                       "a count below zero is no content")
    }

    /// The full map heads All, a compact one heads Topics (topics only) and Moments (moments only), and Summary and
    /// Show notes have none.
    func test_mapRows_fullOnAll_compactOnTopicsAndMoments_noneElsewhere() {
        let rows: [(tab: UltraResultsTab, expected: UltraMapRows?)] = [
            (.all, .all), (.topics, .topics), (.moments, .moments), (.summary, nil), (.notes, nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.mapRows(for: row.tab), row.expected, "\(row.tab)")
        }
    }

    /// Why no map is drawn. The rule is the summary's own, so the table also proves the two agree for every combination.
    func test_notDrawn_isTheReasonTheSummaryIsNil_forEveryCombination() {
        let span = [UltraMapSpan(startSec: 0, endSec: 10)]
        let lengths: [Double?] = [nil, 100]
        for rows in [UltraMapRows.all, .topics, .moments] {
            for hasTopics in [false, true] {
                for hasMoments in [false, true] {
                    for length in lengths {
                        let summary = UltraEpisodeMap.summary(rows: rows, topics: hasTopics ? [span] : [], moments: hasMoments ? span : [],
                                                              length: length)
                        let why = UltraEpisodeMap.notDrawn(rows: rows, hasTopics: hasTopics, hasMoments: hasMoments, length: length)
                        let note = "\(rows) topics \(hasTopics) moments \(hasMoments) length \(String(describing: length))"
                        XCTAssertEqual(why == nil, summary != nil, note)
                        if length == nil { XCTAssertEqual(why, .noLength, "no length is said first: \(note)") }
                        else if summary == nil { XCTAssertEqual(why, .nothingToDraw, note) }
                    }
                }
            }
        }
    }

    func test_allShowsTheFirstThree_andTheVoiceOverStepIsFifteenSeconds() {
        XCTAssertEqual(UltraResultsLayout.shownOnAll, 3)
        XCTAssertEqual(UltraResultsLayout.adjustStepSec, 15)
    }

    // MARK: - A topic's meta line (web: "{min} min · {count} parts"; minutes only, no hours form)

    func test_topicMeta_readsTheMinutesThenThePartCount() {
        let rows: [(totalSec: Int, parts: Int, expected: String, why: String)] = [
            (689, 2, "11 min · 2 parts", "689 s rounds to 11 min"),
            (420, 1, "7 min", "one part: the length alone"),
            (20, 1, "1 min", "under a minute reads 1 min"),
            (20, 3, "1 min · 3 parts", "the floor holds with parts"),
            (0, 1, "1 min", "zero seconds still reads 1 min"),
            (-5, 1, "1 min", "a negative total is clamped, never trapped"),
            (89, 1, "1 min", "89 s is 1.48 min: down"),
            (90, 1, "2 min", "90 s is 1.5 min: up"),
            (1100, 3, "18 min · 3 parts", "the web's 18 min · 3 parts"),
            (3600, 1, "60 min", "an hour is 60 min: minutes only"),
            (3700, 1, "62 min", "3,700 s is 62 min, as the web writes it (no hours form)"),
            (3700, 2, "62 min · 2 parts", "minutes with parts"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.topicMeta(totalSec: row.totalSec, parts: row.parts), row.expected, row.why)
        }
    }

    func test_topicMeta_neverTrapsOnAHostileLength() {
        let capMinutes = UltraResultsLayout.maxSec / 60
        /// The digits of a length, whatever grouping the formatter puts in a number this large.
        func digits(_ text: String) -> String { text.filter(\.isNumber) }
        for (input, why) in [(Int.max, "the largest int"), (5_000_000_000, "above the cap")] {
            let meta = UltraResultsLayout.topicMeta(totalSec: input, parts: 1)
            XCTAssertEqual(digits(meta), "\(capMinutes)", "clamped to the cap, not trapped: \(why)")
            XCTAssertTrue(meta.hasSuffix(" min"), meta)
        }
        XCTAssertEqual(UltraResultsLayout.topicMeta(totalSec: Int.min, parts: 1), "1 min")
    }

    func test_momentMeta_readsStartEndThenLength() {
        let rows: [(start: Int, end: Int, expected: String, why: String)] = [
            (754, 819, "12:34–13:39 · 1:05", "the fixture's first moment"),
            (0, 30, "0:00–0:30 · 0:30", "from the start"),
            (3600, 3725, "1:00:00–1:02:05 · 2:05", "past an hour"),
            (100, 100, "1:40–1:40 · 0:00", "an empty range is not a trap"),
            (200, 100, "3:20–1:40 · 0:00", "a backwards range reads a zero length"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.momentMeta(startSec: row.start, endSec: row.end), row.expected, row.why)
        }
    }

    func test_momentMeta_clampsAHostileRange_insteadOfTrapping() {
        let cap = UltraResultsLayout.maxSec
        let capClock = DurationFormatting.timestamp(TimeInterval(cap))
        XCTAssertEqual(UltraResultsLayout.momentMeta(startSec: 0, endSec: 5_000_000_000), "0:00–\(capClock) · \(capClock)",
                       "an end above the cap reads the cap")
        XCTAssertEqual(UltraResultsLayout.momentMeta(startSec: Int.min, endSec: Int.max), "0:00–\(capClock) · \(capClock)",
                       "extreme ints are clamped before they reach the clock formatter (which traps at 2^63)")
        XCTAssertEqual(UltraResultsLayout.momentMeta(startSec: -50, endSec: 30), "0:00–0:30 · 0:30", "a negative start reads as the start")
    }

    // MARK: - Which moments are drawn

    func test_drawableMoments_dropsAnyMomentThatCannotBeARun_andKeepsTheOrder() {
        func make(_ id: String, _ start: Int, _ end: Int) -> UltraMoment {
            UltraMoment(id: id, startSec: start, endSec: end, title: id, quote: nil, topicId: nil, played: false)
        }
        let kept = [make("a", 0, 10), make("b", 754, 819), make("c", 5, 6)]
        let dropped = [make("neg", -1, 10), make("empty", 30, 30), make("back", 90, 80), make("both", -5, -1),
                       make("huge", Int.min, Int.max / 2)]
        XCTAssertEqual(UltraResultsLayout.drawableMoments([dropped[0], kept[0], dropped[1], kept[1], dropped[2], dropped[3], kept[2]]), kept,
                       "startSec >= 0 and endSec > startSec, the rule UltraRun(moment:) applies")
        XCTAssertEqual(UltraResultsLayout.drawableMoments([dropped[4]]).count, 0, "a start below zero is dropped whatever the end")
        XCTAssertEqual(UltraResultsLayout.drawableMoments([]), [])
    }

    // MARK: - Whole seconds that cannot trap

    func test_wholeSeconds_isAlwaysInRange() {
        let cap = UltraResultsLayout.maxSec
        let rows: [(TimeInterval, Int, String)] = [
            (90.7, 90, "floored"), (0, 0, "zero"), (-5, 0, "negative"), (.nan, 0, "NaN"), (.infinity, cap, "infinity reads the cap"),
            (-.infinity, 0, "negative infinity"), (1e30, cap, "far above the range of Int"), (Double(Int.max), cap, "2^63 itself"),
            (3_599_999_999.5, 3_599_999_999, "just under the cap"),
        ]
        for (input, expected, why) in rows {
            XCTAssertEqual(UltraResultsLayout.wholeSeconds(input), expected, why)
        }
    }

    func test_topicLength_addsThePartsUp_andClamps() {
        let cap = UltraResultsLayout.maxSec
        XCTAssertEqual(UltraResultsLayout.topicLength([UltraPart(startSec: 0, endSec: 100), UltraPart(startSec: 200, endSec: 250)]), 150)
        XCTAssertEqual(UltraResultsLayout.topicLength([UltraPart(startSec: 0, endSec: 5_000_000_000)]), cap, "a part above the cap")
        XCTAssertEqual(UltraResultsLayout.topicLength([UltraPart(startSec: 50, endSec: 10), UltraPart(startSec: 0, endSec: 20)]), 20,
                       "a backwards part counts nothing")
        XCTAssertEqual(UltraResultsLayout.topicLength([UltraPart(startSec: Int.min, endSec: Int.max), UltraPart(startSec: Int.min, endSec: Int.max)]), cap,
                       "extreme ints neither overflow nor trap")
        XCTAssertEqual(UltraResultsLayout.topicLength([]), 0)
    }

    // MARK: - Which topic a moment can offer

    func test_topicLookup_keysEveryTopicByItsId() {
        let a = topic("ultra-topic:a")
        let b = topic("ultra-topic:b", parts: [(0, 30), (100, 140)])
        let lookup = UltraResultsLayout.topicLookup([a, b])
        XCTAssertEqual(lookup.count, 2)
        XCTAssertEqual(lookup["ultra-topic:a"], a)
        XCTAssertEqual(lookup["ultra-topic:b"], b)
        XCTAssertTrue(UltraResultsLayout.topicLookup([]).isEmpty)
        let twin = topic("ultra-topic:a", parts: [(500, 560)])
        XCTAssertEqual(UltraResultsLayout.topicLookup([a, twin])["ultra-topic:a"], a, "a repeated id keeps the first, as the list draws it")
    }

    /// The topics a player can run, in the server's order (web `drawableTopics`): a hand-built one that breaks the topic-parts rules is never
    /// drawn, counted for a tab, or played as an episode. The decoder already drops such a topic; this is the second lock.
    private func brokenAndGoodTopics() -> (broken: [UltraTopic], good: UltraTopic) {
        let tooMany = topic("ultra-topic:7", parts: (0..<7).map { ($0 * 10, $0 * 10 + 5) })
        let overlapping = topic("ultra-topic:o", parts: [(0, 50), (40, 90)])
        let backwards = topic("ultra-topic:b", parts: [(50, 40)])
        let none = topic("ultra-topic:0", parts: [])
        return ([tooMany, overlapping, backwards, none], topic("ultra-topic:g"))
    }

    func test_drawableTopics_dropsEveryTopicWhosePartsBreakTheRules_andKeepsTheOrder() {
        let (broken, good) = brokenAndGoodTopics()
        let first = topic("ultra-topic:first", parts: [(0, 30), (100, 140)])
        XCTAssertEqual(UltraResultsLayout.drawableTopics([broken[0], first, broken[1], broken[2], good, broken[3]]), [first, good])
        XCTAssertEqual(UltraResultsLayout.drawableTopics(broken), [], "none drawable: no Topics tab")
        XCTAssertEqual(UltraResultsLayout.drawableTopics([]), [])
    }

    func test_topicLookup_neverHoldsATopicWhosePartsBreakTheRules() {
        let (broken, good) = brokenAndGoodTopics()
        let lookup = UltraResultsLayout.topicLookup(broken + [good])
        XCTAssertEqual(Array(lookup.keys), ["ultra-topic:g"], "a hand-built topic that breaks the topic-parts rules can never be played as an episode")
    }

    func test_wholeTopic_isOfferedOnlyWhenTheMomentsTopicIsPresent() {
        let present = topic("ultra-topic:present")
        let lookup = UltraResultsLayout.topicLookup([present])
        let rows: [(moment: UltraMoment, expected: UltraTopic?, why: String)] = [
            (moment(topicId: "ultra-topic:present"), present, "its topic is in the list"),
            (moment(topicId: "ultra-topic:dropped"), nil, "a topic id that names no topic (dropped for bad parts, or absent)"),
            (moment(topicId: nil), nil, "a standalone moment"),
            (moment(topicId: ""), nil, "an empty id names nothing"),
            (moment(topicId: "ULTRA-TOPIC:PRESENT"), nil, "ids are matched verbatim"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.wholeTopic(for: row.moment, in: lookup), row.expected, row.why)
        }
        XCTAssertNil(UltraResultsLayout.wholeTopic(for: moment(topicId: "ultra-topic:present"), in: [:]),
                     "no topics at all: no link for any moment")
    }

    // MARK: - Where the topics would be

    func test_topicsNotice_saysSomethingOnlyWhenTheServerGaveUp() {
        let rows: [(hasTopics: Bool, omitted: Bool, retrying: Bool, expected: UltraTopicsNotice, why: String)] = [
            (false, false, false, .none, "an episode that simply has none: no line"),
            (false, false, true, .none, "a re-run with nothing omitted: no line either"),
            (false, true, false, .omitted, "the picker gave up: the line and Try again"),
            (false, true, true, .retrying, "a re-run is pending: the retrying line, no button"),
            (true, false, false, .none, "topics are listed"),
            (true, true, false, .none, "topics win over a stale omitted flag"),
            (true, false, true, .none, "a house re-run over listed topics says nothing"),
            (true, true, true, .none, "topics win"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.topicsNotice(hasTopics: row.hasTopics, omitted: row.omitted, retrying: row.retrying),
                           row.expected, row.why)
        }
    }

    // MARK: - A row's play control

    func test_rowRun_followsTheRunPlayerOnlyForThisRow() {
        let all: [UltraRunPlayer.Status] = [.idle, .loading, .playing, .paused, .jumping, .failed]
        let thisRow: [UltraRunPlayer.Status: UltraRowRun] = [
            .idle: .idle, .loading: .loading, .playing: .playing, .jumping: .playing, .paused: .paused, .failed: .failed,
        ]
        for status in all {
            XCTAssertEqual(UltraResultsLayout.rowRun(clipId: "c", runClipId: "c", status: status), thisRow[status], "\(status)")
            XCTAssertEqual(UltraResultsLayout.rowRun(clipId: "c", runClipId: "other", status: status), .idle,
                           "another row's run is not this row's (\(status))")
            XCTAssertEqual(UltraResultsLayout.rowRun(clipId: "c", runClipId: nil, status: status), .idle,
                           "no run at all (\(status))")
        }
    }

    func test_action_isPlayPauseResume_andNothingWhileLoading() {
        let rows: [(UltraRowRun, UltraRowAction)] = [
            (.idle, .play), (.loading, .nothing), (.playing, .pause), (.paused, .resume), (.failed, .play),
        ]
        for (state, expected) in rows {
            XCTAssertEqual(UltraResultsLayout.action(for: state), expected, "\(state)")
        }
    }

    // MARK: - The reads

    func test_shouldLoadEpisode_onlyForAnEpisodeSomeoneSaysIsReady() {
        let rows: [(held: UltraEpisodeState?, request: UltraRequest?, expected: Bool, why: String)] = [
            (nil, nil, false, "nobody knows the episode"),
            (state(.ready), nil, true, "the podcast's read lists it ready"),
            (nil, request(.ready), true, "the request list says ready"),
            (state(.processing), nil, false, "still processing"),
            (state(.available), nil, false, "available, not unlocked"),
            (state(.failed), request(.failed), false, "failed"),
            (state(.processing), request(.ready), true, "the request list is newer than the held row"),
            (state(.ready), request(.processing), true, "a ready row is ready"),
            (state(.unknown("ready ")), nil, false, "an unknown word is not ready"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.shouldLoadEpisode(held: row.held, request: row.request), row.expected, row.why)
        }
    }

    // MARK: - The one jump note per screen (web JumpNote)

    func test_jumpLine_isTheNoteWhileItShows_andTheNeutralLineForTheRestOfTheJump() {
        let own: Set<String> = ["ultra-topic:a", "ultra-moment:m"]
        let rows: [(status: UltraRunPlayer.Status, note: Bool, expected: UltraJumpLine?, why: String)] = [
            (.jumping, false, .jumpingAhead, "jumping, before the note shows (the chime), or with the note off: the neutral line"),
            (.jumping, true, .laterInEpisode, "the note shows from step 3 of the jump"),
            (.playing, true, .laterInEpisode, "the note stays about three seconds after the part plays"),
            (.paused, true, .laterInEpisode, "a flag that is still on is shown"),
            (.loading, true, .laterInEpisode, "a flag that is still on is shown"),
            (.playing, false, nil, "an ordinary part: no line"),
            (.paused, false, nil, "paused outside a jump: no line"),
            (.loading, false, nil, "loading outside a jump: no line"),
            (.idle, false, nil, "no run"),
            (.idle, true, nil, "a flag left on by a run that is over draws nothing"),
            (.failed, true, nil, "a failed run draws its failure block, not a jump"),
            (.failed, false, nil, "a failed run"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.jumpLine(status: row.status, showsJumpNote: row.note,
                                                       runClipId: "ultra-topic:a", ownClipIds: own), row.expected, row.why)
        }
    }

    /// The note belongs to the screen whose run it is: a topic the Up Next queue or another sheet is playing shows nothing here.
    func test_jumpLine_isThisScreensOnly() {
        let own: Set<String> = ["ultra-topic:a", "ultra-moment:m"]
        for status in [UltraRunPlayer.Status.jumping, .playing, .paused, .loading] {
            for note in [true, false] {
                XCTAssertNil(UltraResultsLayout.jumpLine(status: status, showsJumpNote: note, runClipId: "ultra-topic:other", ownClipIds: own),
                             "another episode's run (\(status), note \(note))")
                XCTAssertNil(UltraResultsLayout.jumpLine(status: status, showsJumpNote: note, runClipId: nil, ownClipIds: own), "no run id")
                XCTAssertNil(UltraResultsLayout.jumpLine(status: status, showsJumpNote: note, runClipId: "ultra-topic:a", ownClipIds: []),
                             "an episode with no clips of its own")
            }
        }
        XCTAssertEqual(UltraResultsLayout.jumpLine(status: .jumping, showsJumpNote: true, runClipId: "ultra-moment:m", ownClipIds: own),
                       .laterInEpisode, "a moment of this result is this screen's too")
    }

    // MARK: - The player while a run owns it

    func test_ownsPlayer_isALiveRunWhoseCurrentItemIsOneOfItsParts() {
        let rows: [(status: UltraRunPlayer.Status, isPart: Bool, expected: Bool, why: String)] = [
            (.loading, true, true, "a part loading: the banner and Stop are already needed"),
            (.playing, true, true, "playing"),
            (.paused, true, true, "paused"),
            (.jumping, true, true, "the jump is the run's"),
            (.idle, true, false, "no run: whatever the engine holds, the player is the episode's"),
            (.failed, true, false, "a failed run's session is over; its failure block lives on the results"),
            (.loading, false, false, "the engine's item is not a part (the run has not loaded one, or another episode took over)"),
            (.playing, false, false, "a run that says playing over an item that is not its part draws nothing"),
            (.paused, false, false, "paused over another item"),
            (.jumping, false, false, "jumping over another item"),
            (.idle, false, false, "nothing"),
            (.failed, false, false, "nothing"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.ownsPlayer(status: row.status, itemIsRunPart: row.isPart), row.expected, row.why)
        }
    }

    /// The item is judged only for a run that is on: a player with no run (every listener's, nearly always) asks nothing of the
    /// item, which keeps the per-tick work of the two player views what it was.
    func test_ownsPlayer_asksTheItemOnlyForALiveRun() {
        for status in [UltraRunPlayer.Status.idle, .failed] {
            var asked = false
            _ = UltraResultsLayout.ownsPlayer(status: status, itemIsRunPart: { asked = true; return true }())
            XCTAssertFalse(asked, "\(status): the item is not read")
        }
        for status in [UltraRunPlayer.Status.loading, .playing, .paused, .jumping] {
            var asked = false
            _ = UltraResultsLayout.ownsPlayer(status: status, itemIsRunPart: { asked = true; return true }())
            XCTAssertTrue(asked, "\(status): the item decides")
        }
    }

    /// Every part load sets the engine's buffering flag, the jump's own paused load included. The play control would show a spinner
    /// and say "Loading" over a jump it is meant to read Pause for; buffering shows again once the part plays.
    func test_showsLoading_isBufferingExceptDuringTheJump() {
        let rows: [(buffering: Bool, jumping: Bool, expected: Bool, why: String)] = [
            (false, false, false, "nothing loads"),
            (true, false, true, "an ordinary load or stall: the spinner, as today"),
            (true, true, false, "the jump's paused load: the button reads Pause"),
            (false, true, false, "the jump with the load done"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.showsLoading(isBuffering: row.buffering, isJumping: row.jumping), row.expected, row.why)
        }
    }

    // MARK: - The episode the player's controls act on

    /// While a run owns the player the engine's current item is a PART: its id is `ultra-topic:…#n` and its title is the topic's. Add
    /// Note, Share and Details keyed to it write a note under an id no episode has and ask `/share/create` about a guid the server has
    /// never seen. The controls act on the run's source episode instead; the file position they use is already episode time.
    func test_playerEpisode_isTheRunsSourceWhileARunOwnsThePlayer_andTheItemOtherwise() throws {
        let source = UltraRunSource(episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
                                    audioUrl: "https://cdn.example.com/ep.mp3", episodeTitle: "The Episode", podcastTitle: "The Show",
                                    artworkUrl: "https://art.example.com/ep.jpg", durationSeconds: 7200)
        let run = try XCTUnwrap(UltraRun(topic: topic("ultra-topic:t1", parts: [(100, 160), (400, 460)])))
        let part = QueueItem.ultraPart(run: run, index: 1, source: source, localFile: nil)
        var other = QueueItem(id: "other-guid", title: "Another Episode", podcastTitle: "Another Show", audioUrl: "https://cdn.example.com/other.mp3",
                              artworkUrl: nil, durationSeconds: 1800, podcastUrl: "https://feed.example.com/other", pubDate: nil)
        other.transcriptUrl = "https://cdn.example.com/other.vtt"
        XCTAssertEqual(part.id, "ultra-topic:t1#2", "precondition: the item a run puts in the engine is a part")
        XCTAssertEqual(part.title, "A topic", "precondition: and it carries the TOPIC's title")

        let sourceEpisode = UltraResultsLayout.PlayerEpisode(guid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
                                                             audioUrl: "https://cdn.example.com/ep.mp3", title: "The Episode",
                                                             podcastTitle: "The Show", artworkUrl: "https://art.example.com/ep.jpg",
                                                             transcriptUrl: nil, isRunSource: true)
        let itemEpisode = { (item: QueueItem) in
            UltraResultsLayout.PlayerEpisode(guid: item.id, podcastUrl: item.podcastUrl, audioUrl: item.audioUrl, title: item.title,
                                             podcastTitle: item.podcastTitle, artworkUrl: item.artworkUrl, transcriptUrl: item.transcriptUrl,
                                             isRunSource: false)
        }
        let rows: [(item: QueueItem, source: UltraRunSource?, owns: Bool, expected: UltraResultsLayout.PlayerEpisode, why: String)] = [
            (part, source, true, sourceEpisode, "a run owns the player: the controls act on its source episode, not the part"),
            (part, source, false, itemEpisode(part), "the run is idle or failed (or another item took the engine): the item is what it is"),
            (part, nil, true, itemEpisode(part), "EDGE: a run that owns the player without a source cannot name an episode: the item, unchanged"),
            (other, source, true, itemEpisode(other), "EDGE: the engine holds another episode: never swap it for the run's source, even if the caller says the run owns it"),
            (other, nil, false, itemEpisode(other), "no run (nearly every listener): exactly the item, its transcript address included"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.playerEpisode(for: row.item, runSource: row.source, ownsPlayer: row.owns), row.expected, row.why)
        }
    }

    // MARK: - Try again failed (web: the toast "That didn't work. Try again.")

    func test_tryAgainFailed_isAnyRefusal_orARateLimit() {
        let allowance = UltraAttemptRefusal.allowance(UltraCreditsRefusal(balance: 1, needed: 5, refillAt: nil))
        let rows: [(refusal: UltraAttemptRefusal?, rateLimited: Bool, expected: Bool, why: String)] = [
            (nil, false, false, "an answer: nothing failed"),
            (.reason("episode_not_ready"), false, true, "a refusal with a reason word"),
            (.reason(nil), false, true, "a transport failure or an unknown one"),
            (allowance, false, true, "an allowance refusal is a failure of this try too"),
            (nil, true, true, "a 429 records no refusal but the try did not go through"),
            (.reason("x"), true, true, "both"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.tryAgainFailed(refusal: row.refusal, rateLimited: row.rateLimited), row.expected, row.why)
        }
    }

    // MARK: - The VoiceOver adjust on the joined time line

    func test_adjustedSeek_stepsFifteenSeconds_andStaysInsideTheRun() {
        let rows: [(elapsed: TimeInterval, total: TimeInterval, direction: UltraAdjustDirection, expected: TimeInterval, why: String)] = [
            (100, 600, .increment, 115, "forward 15 s"),
            (100, 600, .decrement, 85, "back 15 s"),
            (5, 600, .decrement, 0, "back past the start clamps to the start"),
            (0, 600, .decrement, 0, "at the start"),
            (590, 600, .increment, 600, "forward past the end clamps to the end"),
            (600, 600, .increment, 600, "at the end"),
            (.nan, 600, .increment, 15, "an unknown position reads as the start"),
            (.infinity, 600, .decrement, 585, "an infinite position is clamped to the end first"),
            (10, 0, .increment, 0, "a run with no length goes nowhere"),
            (10, .nan, .increment, 0, "an unknown length goes nowhere"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.adjustedSeek(elapsed: row.elapsed, total: row.total, direction: row.direction),
                           row.expected, row.why)
        }
    }

    // MARK: - The run source carries the measured length

    /// A moment or topic played from a results row builds its run source from the episode the sheet shows. The length Ultra measured
    /// for that episode travels with it, so the run block can say the times are approximate for the loaded copy.
    @MainActor
    func test_aScreenRunSource_carriesTheMeasuredLength() throws {
        let episode = Episode(guid: "g1", title: "The Episode", audioUrl: "https://cdn.example.com/ep.mp3", durationSeconds: 3600)
        let rows: [(measured: Int?, why: String)] = [
            (3541, "the measured length stays on the source"),
            (nil, "no measurement stays no measurement"),
            (0, "EDGE: a zero is carried as it came; the comparison treats it as no measurement"),
        ]
        for row in rows {
            let source = try XCTUnwrap(UltraRunSource(episode: episode, measuredDurationSec: row.measured), row.why)
            XCTAssertEqual(source.measuredDurationSec, row.measured, row.why)
            XCTAssertEqual(source.episodeGuid, "g1", "and it is still the episode's own source")
            XCTAssertEqual(source.durationSeconds, 3600)
        }
        XCTAssertNil(UltraRunSource(episode: Episode(guid: "g2", title: "T", audioUrl: nil), measuredDurationSec: 3541),
                     "EDGE: an episode with no audio address has nothing to play, measured or not")
        XCTAssertNil(try XCTUnwrap(UltraRunSource(episode: episode)).measuredDurationSec, "the one-argument form carries none")
    }
}
