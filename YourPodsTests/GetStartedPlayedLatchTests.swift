import XCTest
import Observation
import os
import SwiftData
@testable import YourPods

/// The "Get started" played latch and the one-time listening check that answers for a library older than the latch.
/// The latch hangs off the playback path, where a mistake is silent: a write on every tick, a check on the main thread, or a
/// launch that never activates the card for a listener who finished onboarding on an earlier build.
@MainActor
final class GetStartedPlayedLatchTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "GetStartedPlayedLatchTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    // MARK: - The edge

    func test_onPlaybackStarted_firesOnlyOnTheFalseToTrueEdge() {
        let audio = AudioManager(queueDefaults: defaults, queuePersistenceReadOnly: true)
        var started = 0
        audio.onPlaybackStarted = { started += 1 }
        for value in [true, true, false, true] { audio.isPlaying = value }
        XCTAssertEqual(started, 2, "a play and a resume start playback; a repeat true and a pause do not")
    }

    // MARK: - The listening check

    func test_listeningCheck_findsListenedOrPlayed_andNothingInAnEmptyLibrary() async throws {
        let rows: [(name: String, listenedSeconds: Int?, isPlayed: Bool, expected: Bool)] = [
            ("empty library", nil, false, false),
            ("an episode listened to for 30 s", 30, false, true),
            ("a played episode", 0, true, true),
            ("an untouched episode", 0, false, false),
        ]
        for row in rows {
            // One container per row, so a row that finds something can't make a later row's answer.
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            if let seconds = row.listenedSeconds {
                let podcast = Podcast(url: "https://example.com/feed-\(UUID().uuidString)", title: "Show")
                container.mainContext.insert(podcast)
                let episode = Episode(guid: UUID().uuidString, title: "Episode", podcast: podcast)
                episode.listenedSeconds = seconds
                episode.isPlayed = row.isPlayed
                container.mainContext.insert(episode)
                try container.mainContext.save()   // the check reads on its own context, which sees saved rows only
            }
            let found = try await GetStartedListeningCheck.hasListening(in: container)
            XCTAssertEqual(found, row.expected, row.name)
        }
    }

    // MARK: - The latch through SettingsManager (characterization pins for its members)

    func test_secondRecordPlaybackStarted_writesNothing_andTellsNoObserver() {
        guard let counting = GetStartedCountingDefaults(suiteName: suiteName) else { return XCTFail("no counting defaults") }
        let settings = SettingsManager(defaults: counting)

        let firstTold = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = settings.hasEverPlayed } onChange: { firstTold.withLock { $0 += 1 } }
        let before = counting.writtenKeys.count
        settings.recordPlaybackStarted()
        XCTAssertEqual(Set(counting.writtenKeys.dropFirst(before)), ["hasEverPlayed"], "control: the first play writes the latch")
        XCTAssertEqual(firstTold.withLock { $0 }, 1, "control: the first play tells an observer")
        XCTAssertEqual(settings.hasEverPlayed, true)

        let secondTold = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = settings.hasEverPlayed } onChange: { secondTold.withLock { $0 += 1 } }
        let afterFirst = counting.writtenKeys.count
        settings.recordPlaybackStarted()
        XCTAssertEqual(Array(counting.writtenKeys.dropFirst(afterFirst)), [], "a second play must write nothing")
        XCTAssertEqual(secondTold.withLock { $0 }, 0, "a second play must tell no observer")
    }

    func test_reopened_neverClearsHasEverPlayed() {
        let settings = SettingsManager(defaults: defaults)
        settings.recordPlaybackStarted()
        settings.getStarted = GetStartedRecord(status: .hidden, handTicks: [.play], sawExample: true, sawEverywhere: true)
        settings.getStarted = settings.getStarted.reopened()
        XCTAssertEqual(settings.getStarted, GetStartedRecord(status: .active),
                       "control: the reopen was written, clearing the device marks")
        XCTAssertEqual(settings.hasEverPlayed, true, "reopening the card never forgets that the listener has played")
        XCTAssertEqual(SettingsManager(defaults: defaults).hasEverPlayed, true)
    }

    /// The launch decision, in the order `YourPodsApp` runs it: a listener onboarded on an earlier build (so ContentView's
    /// `.onChange` never fires) gets the one-time check, then the activation.
    func test_launchSequence_activatesAnAlreadyOnboardedListener_afterTheCheckAnswers() async throws {
        let settings = SettingsManager(defaults: defaults)
        settings.hasCompletedOnboarding = true
        XCTAssertEqual(settings.getStarted.status, .unknown)
        XCTAssertNil(settings.hasEverPlayed)

        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let podcast = Podcast(url: "https://example.com/feed", title: "Show")
        container.mainContext.insert(podcast)
        let episode = Episode(guid: "e1", title: "Episode", podcast: podcast)
        episode.listenedSeconds = 120
        container.mainContext.insert(episode)
        try container.mainContext.save()

        if settings.hasEverPlayed == nil {
            settings.recordListeningCheck(found: try await GetStartedListeningCheck.hasListening(in: container))
        }
        settings.activateGetStartedIfEligible()

        XCTAssertEqual(settings.getStarted.status, .active)
        XCTAssertEqual(settings.hasEverPlayed, true, "the card first appears with Play an episode already decided")
    }

    // MARK: - Source guards

    private func source(_ repoRelativePath: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(repoRelativePath), encoding: .utf8)
    }

    /// The text of the `{ … }` that opens at or after `index`.
    private func block(after index: Int, in text: [Character]) throws -> Range<Int> {
        var open = index
        while open < text.count, text[open] != "{" { open += 1 }
        XCTAssertLessThan(open, text.count, "no block after index \(index)")
        let close = try XCTUnwrap(SourceScanning.matching(text, open: open), "unbalanced block")
        return open..<(close + 1)
    }

    func test_theTimeObserver_neverRecordsPlayback() throws {
        let text = SourceScanning.masked(try source("YourPods/YourPods/Audio/AudioManager.swift"))
        let calls = SourceScanning.indices(of: "addPeriodicTimeObserver(", in: text)
        XCTAssertFalse(calls.isEmpty, "no addPeriodicTimeObserver( in AudioManager.swift: this guard proves nothing")
        for call in calls {
            let open = call + "addPeriodicTimeObserver".count
            let closeParen = try XCTUnwrap(SourceScanning.matching(text, open: open))
            let closure = String(text[try block(after: closeParen, in: text)])
            XCTAssertTrue(closure.contains("handlePlayerClock"), "control: the extracted closure is the time observer's")
            XCTAssertFalse(closure.contains("onPlaybackStarted"), "the periodic time observer must never raise the latch")
            XCTAssertFalse(closure.contains("recordPlaybackStarted"), "the periodic time observer must never record playback")
        }

        let isPlaying = try XCTUnwrap(SourceScanning.indices(of: "var isPlaying: Bool = false {", in: text).first)
        let didSet = String(text[try block(after: isPlaying, in: text)])
        XCTAssertTrue(didSet.contains("onPlaybackStarted?()"), "isPlaying's didSet must raise onPlaybackStarted on its edge")
    }

    func test_theListeningCheck_runsOffMain() throws {
        let text = String(SourceScanning.masked(try source("YourPods/YourPods/Services/GetStartedListeningCheck.swift")))
        XCTAssertTrue(text.contains("@concurrent nonisolated static func hasListening"),
                      "the listening check must run off the main actor (no synchronous SwiftData on main)")
    }

    func test_theAppWiresTheLatch_inSharedCode() throws {
        let raw = try source("YourPods/YourPods/YourPodsApp.swift")
        let rawChars = Array(raw)
        let text = SourceScanning.masked(raw)
        XCTAssertEqual(text.count, rawChars.count, "masking keeps every index")

        let wire = try XCTUnwrap(SourceScanning.indices(of: "audio.onPlaybackStarted =", in: text).first,
                                 "YourPodsApp never wires audio.onPlaybackStarted")
        // The marker is a comment, which masking blanks: find it in the raw text, at the same index.
        let p2 = try XCTUnwrap(SourceScanning.indices(of: "// ── Chain Live Activity", in: rawChars).first)
        XCTAssertLessThan(wire, p2, "the latch is wired before the iOS-only P2 block")
        XCTAssertFalse(SourceScanning.indices(of: "audio.onPlaybackStarted =", in: SourceScanning.prepared(raw)).isEmpty,
                       "the latch is wired in code the Mac builds too")

        let repair = try XCTUnwrap(SourceScanning.indices(of: "repairForgedPlayedStateIfNeeded()", in: text).first)
        let check = try XCTUnwrap(SourceScanning.indices(of: "GetStartedListeningCheck.hasListening(in:", in: text).first,
                                  "the launch never runs the listening check")
        let activate = try XCTUnwrap(SourceScanning.indices(of: "activateGetStartedIfEligible()", in: text).first,
                                     "the launch never activates the card")
        XCTAssertLessThan(repair, check, "the check reads the library after the forged-played repair")
        XCTAssertLessThan(check, activate, "the card is activated after the check has answered")

        let gates = try SourceScanning.indices(of: "if launchPersistence.allowsLaunchWriters", in: text)
            .map { try block(after: $0, in: text) }
        XCTAssertTrue(gates.contains { $0.contains(check) && $0.contains(activate) },
                      "the check and the activation both sit under launchPersistence.allowsLaunchWriters")
        // Activation must not depend on the check: a thrown check (asked again next launch) still activates the card.
        let unanswered = try XCTUnwrap(SourceScanning.indices(of: "if settingsManager.hasEverPlayed == nil", in: text).first)
        let checkBranch = try block(after: unanswered, in: text)
        XCTAssertTrue(checkBranch.contains(check), "control: the check runs only while the latch has no answer")
        XCTAssertFalse(checkBranch.contains(activate), "the activation runs whether or not the check ran or threw")

        let content = SourceScanning.masked(try source("YourPods/YourPods/Views/ContentView.swift"))
        let onChange = try XCTUnwrap(
            SourceScanning.indices(of: ".onChange(of: settingsManager.hasCompletedOnboarding)", in: content).first)
        let handler = try block(after: onChange, in: content)
        let calls = SourceScanning.indices(of: "activateGetStartedIfEligible()", in: content)
        XCTAssertFalse(calls.isEmpty, "control: ContentView activates the card at the end of onboarding")
        for call in calls {
            XCTAssertTrue(handler.contains(call), "ContentView activates the card outside the onboarding onChange")
        }
    }
}

/// Records the key of every write made through it. `set(Bool)` may route through `set(Any?)`, so a key can appear twice
/// for one write: compare the keys, not the count.
final class GetStartedCountingDefaults: UserDefaults {
    private(set) var writtenKeys: [String] = []
    override func set(_ value: Any?, forKey defaultName: String) {
        writtenKeys.append(defaultName)
        super.set(value, forKey: defaultName)
    }
    override func set(_ value: Bool, forKey defaultName: String) {
        writtenKeys.append(defaultName)
        super.set(value, forKey: defaultName)
    }
}
