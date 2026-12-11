import XCTest
@testable import YourPods

/// The presentation seam between the transcript reader and Ultra's store: the seven provider
/// members, the Mac's "prefer generated" fold and the Transcript button gate.
@MainActor
final class TranscriptSourceInputsTests: XCTestCase {

    // MARK: - The Mac fold

    /// Characterisation: `applyingMacPreference` has its own table in `TranscriptSourceAccessTests`. This is a
    /// table over the five stored shapes of the global key, which the Mac composition calls with `preferGeneratedOnThisMac`.
    func test_macFold_appliesOnlyWhenTheGlobalReadsAsUnset() {
        let rows: [(global: String?, preferGenerated: Bool, expected: String?)] = [
            (nil, true, "mine"), (nil, false, nil),
            ("someFuture", true, "mine"), ("someFuture", false, "someFuture"),
            ("ultra", true, "ultra"), ("ultra", false, "ultra"),
            ("publisher", true, "publisher"), ("publisher", false, "publisher"),
            ("mine", true, "mine"), ("mine", false, "mine"),
        ]
        for row in rows {
            let base = TranscriptSourceInputs(episodeChoice: .publisher, podcastOverride: "ultra", global: row.global, ultraURL: "https://u/t.json")
            let folded = TranscriptSourceInputs.applyingMacPreference(base, preferGenerated: row.preferGenerated)
            XCTAssertEqual(folded.global, row.expected, "global \(row.global ?? "nil"), prefer \(row.preferGenerated)")
            XCTAssertEqual(folded.episodeChoice, base.episodeChoice, "the one-off pick is never touched")
            XCTAssertEqual(folded.podcastOverride, base.podcastOverride, "nor the podcast's override")
            XCTAssertEqual(folded.ultraURL, base.ultraURL, "nor Ultra's file")
        }
    }

    // MARK: - The iOS context forwards every member

    private static func descriptor(guid: String = "episode", transcriptURL: String? = nil) -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: "https://feed.example/feed", guid: guid), episodeTitle: "Episode",
            podcastTitle: "Podcast", feedLanguage: "en", audioURL: "https://feed.example/\(guid).mp3", transcriptURL: transcriptURL,
            transcriptType: nil, durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }

    /// What the stand-in lookup was asked, in order.
    @MainActor private final class Calls {
        var log: [String] = []
        var chosen: [(UltraSource, UltraSourceKind, TranscriptEpisodeID)] = []
    }

    /// Called through `any TranscriptPresentationProviding`, so a witness the context does not declare (which would resolve to the
    /// extension's default, nil or false or a no-op) fails here instead of compiling quietly.
    func test_theIOSContext_forwardsEveryMember_throughTheProtocol() async throws {
        let context = TranscriptPresentationContext()
        let provider: any TranscriptPresentationProviding = context
        let episode = Self.descriptor()

        // No lookup: the defaults.
        XCTAssertNil(provider.transcriptSourceInputs(for: episode))
        provider.chooseUltraSource(.ultra, kind: .transcript, for: episode)
        await provider.prepareUltraFiles(for: episode)
        XCTAssertFalse(provider.ultraTranscriptMayExist(for: episode))
        XCTAssertNil(provider.ultraMeasuredDuration(for: episode))
        XCTAssertNil(provider.ultraRatingTarget(for: episode))
        XCTAssertNil(provider.ultraVoteBook())

        // A lookup whose every answer differs from the default.
        let calls = Calls()
        let sentinelTarget = UltraVoteTarget(feedUrl: "https://f", guid: "episode", enclosureUrl: nil, generation: 4, kind: .transcript)
        let suite = "TranscriptSourceInputsTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let book = UltraVoteBook(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), account: { nil })
        let sentinel = TranscriptSourceInputs(episodeChoice: .ultra, podcastOverride: "publisher", global: "ultra", ultraURL: "https://u/t.json")
        context.ultraLookup = UltraTranscriptLookup(
            inputs: { d in calls.log.append("inputs \(d.id.guid)"); return sentinel },
            choose: { source, kind, d in calls.log.append("choose"); calls.chosen.append((source, kind, d.id)) },
            prepare: { d in calls.log.append("prepare \(d.id.guid)") },
            mayExist: { d in calls.log.append("mayExist \(d.id.guid)"); return true },
            measuredDurationSec: { d in calls.log.append("duration \(d.id.guid)"); return 3541 },
            ratingTarget: { d in calls.log.append("rating \(d.id.guid)"); return sentinelTarget },
            votes: { calls.log.append("votes"); return book })

        XCTAssertEqual(provider.transcriptSourceInputs(for: episode), sentinel, "inputs, unfolded: the iOS context applies no Mac preference")
        provider.chooseUltraSource(.publisher, kind: .chapters, for: episode)
        await provider.prepareUltraFiles(for: episode)
        XCTAssertTrue(provider.ultraTranscriptMayExist(for: episode))
        XCTAssertEqual(provider.ultraMeasuredDuration(for: episode), 3541)
        XCTAssertEqual(provider.ultraRatingTarget(for: episode), sentinelTarget)
        XCTAssertTrue(provider.ultraVoteBook() === book)
        XCTAssertEqual(calls.log, ["inputs episode", "choose", "prepare episode", "mayExist episode", "duration episode",
                                   "rating episode", "votes"],
                       "each member reached its own closure, once, with the episode it was given")
        XCTAssertEqual(calls.chosen.count, 1)
        XCTAssertEqual(calls.chosen.first?.0, .publisher)
        XCTAssertEqual(calls.chosen.first?.1, .chapters)
        XCTAssertEqual(calls.chosen.first?.2, episode.id)
    }

    // MARK: - Both conformers declare the witnesses

    private func sourceText(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text between the braces of the declaration that starts with `signature`, found by counting braces, with whole-line
    /// comments dropped. A scan scoped to a whole file matches the protocol's own `func` lines and its extension defaults, which
    /// carry the same text, so it could never fail; scoped to one type's body it can.
    private func body(of signature: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: signature), "no `\(signature)` in the source")
        let open = try XCTUnwrap(text[start.lowerBound...].firstIndex(of: "{"), "`\(signature)` has no body")
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 {
                    return String(text[text.index(after: open)..<index]).split(separator: "\n", omittingEmptySubsequences: false)
                        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
                }
            }
            index = text.index(after: index)
        }
        XCTFail("`\(signature)` is not closed")
        return ""
    }

    private static let witnessNames = ["transcriptSourceInputs", "chooseUltraSource", "prepareUltraFiles",
                                       "ultraTranscriptMayExist", "ultraMeasuredDuration", "ultraRatingTarget", "ultraVoteBook"]

    /// The protocol's own declaration of each of the seven members, as written there.
    private func protocolSignatures() throws -> [String] {
        let provider = try sourceText("YourPods/YourPods/Services/TranscriptGenerationProviding.swift")
        let declaration = try body(of: "protocol TranscriptPresentationProviding", in: provider)
        let lines = declaration.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return try Self.witnessNames.map { name in
            try XCTUnwrap(lines.first { $0.hasPrefix("func \(name)(") }, "the protocol no longer declares `\(name)`")
        }
    }

    /// A protocol witness that does not match the protocol's signature compiles quietly and never runs: the call resolves to the
    /// extension's default. The Mac file is not compiled into the iOS tests, so this reads both conformers' sources.
    func test_bothConformers_declareEveryWitness_withTheProtocolsSignatures() throws {
        let signatures = try protocolSignatures()
        XCTAssertEqual(signatures.count, 7, "the scan finds the seven declarations it is meant to check")

        let provider = try sourceText("YourPods/YourPods/Services/TranscriptGenerationProviding.swift")
        let ios = try body(of: "final class TranscriptPresentationContext", in: provider)
        let mac = try body(of: "final class MacTranscriptUIComposition", in: try sourceText("YourPods/YourPods/Services/Transcription/MacTranscriptUIComposition.swift"))
        for (conformer, text) in [("TranscriptPresentationContext", ios), ("MacTranscriptUIComposition", mac)] {
            for signature in signatures {
                XCTAssertTrue(text.contains(signature), "\(conformer) does not declare `\(signature)`")
            }
        }
        // Scoped to the conformer: the protocol's own lines and the extension's defaults are outside both bodies.
        XCTAssertFalse(ios.contains("protocol TranscriptPresentationProviding"), "the iOS scope is the context's body alone")
        XCTAssertFalse(mac.contains("extension TranscriptPresentationProviding"), "the Mac scope is the composition's body alone")
    }

    /// The Mac applies its Prefer Generated setting as the lowest-priority default; the iOS context has no such setting.
    func test_theMacWitness_foldsThroughApplyingMacPreference_withThePreferenceItOwns() throws {
        let mac = try body(of: "final class MacTranscriptUIComposition", in: try sourceText("YourPods/YourPods/Services/Transcription/MacTranscriptUIComposition.swift"))
        let signature = try XCTUnwrap(try protocolSignatures().first { $0.hasPrefix("func transcriptSourceInputs(") })
        let witness = try body(of: signature, in: mac)
        let flat = witness.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertEqual(flat, "TranscriptSourceInputs.applyingMacPreference(ultraLookup?.inputs(episode), preferGenerated: preferGeneratedOnThisMac)")
    }

    // MARK: - The Transcript button gate

    @MainActor private final class GateProvider: TranscriptPresentationProviding {
        var episodeResolver: PlaybackEpisodeResolver? { nil }
        let transcriptGenerator: (any TranscriptGenerating)?
        let expectsGenerator = true
        var actionOwner: TranscriptGenerationActionOwner? { nil }
        let preferGeneratedOnThisMac = false
        let preferenceRevision: UInt64 = 0
        /// The episodes Ultra reports a transcript may exist for.
        let mayExist: Set<TranscriptEpisodeID>
        /// How often Ultra's lookup was asked.
        private(set) var mayExistCalls = 0
        init(generator: (any TranscriptGenerating)?, mayExist: Set<TranscriptEpisodeID>) {
            transcriptGenerator = generator
            self.mayExist = mayExist
        }
        func ultraTranscriptMayExist(for episode: TranscriptEpisodeDescriptor) -> Bool {
            mayExistCalls += 1
            return mayExist.contains(episode.id)
        }
    }

    @MainActor private final class GateGenerator: TranscriptGenerating {
        var speechIsAvailable: Bool
        init(speech: Bool = true) { speechIsAvailable = speech }
        func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .ready }
        func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { nil }
        func generate(_ episode: TranscriptEpisodeDescriptor,
                      progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
            Transcript(items: [], type: "text/plain")
        }
        func cancel(episodeID: TranscriptEpisodeID) {}
    }

    func test_buttonGate_isShownForAURL_aGenerator_orAnUltraTranscriptThatMayExist() {
        // Literal expected column (a URL, a generator, an Ultra transcript that may exist), not the rule restated.
        let table: [(url: String?, generator: Bool, mayExist: Bool, shown: Bool)] = [
            (nil, false, false, false),
            (nil, false, true, true),
            (nil, true, false, true),
            (nil, true, true, true),
            ("https://feed.example/t.vtt", false, false, true),
            ("https://feed.example/t.vtt", false, true, true),
            ("https://feed.example/t.vtt", true, false, true),
            ("https://feed.example/t.vtt", true, true, true),
            // An empty address is no address.
            ("", false, false, false),
            ("", false, true, true),
        ]
        for row in table {
            let episode = Self.descriptor(transcriptURL: row.url)
            let provider = GateProvider(generator: row.generator ? GateGenerator() : nil, mayExist: row.mayExist ? [episode.id] : [])
            XCTAssertEqual(TranscriptButtonGate.isShown(descriptor: episode, presentation: provider), row.shown,
                           "url \(row.url ?? "nil"), generator \(row.generator), may exist \(row.mayExist)")
        }

        // The question is about this episode, not any.
        let other = GateProvider(generator: nil, mayExist: [Self.descriptor(guid: "another").id])
        XCTAssertFalse(TranscriptButtonGate.isShown(descriptor: Self.descriptor(), presentation: other),
                       "Ultra has a transcript for another episode only")
        // No provider: only the episode's own address can show the button.
        XCTAssertTrue(TranscriptButtonGate.isShown(descriptor: Self.descriptor(transcriptURL: "https://feed.example/t.vtt"), presentation: nil))
        XCTAssertFalse(TranscriptButtonGate.isShown(descriptor: Self.descriptor(), presentation: nil))
    }

    /// The gate runs in the players' and the episode sheet's `body`, which re-render on every playback tick, so its operands are asked
    /// cheapest-first: an episode that names a publisher transcript, or a Mac with a generator, never reaches Ultra's lookup. Reordering
    /// them would put the store read on the tick for the common case.
    func test_buttonGate_asksUltraLast_soTheCommonCaseNeverReachesTheLookup() {
        let rows: [(name: String, url: String?, generator: Bool, lookups: Int)] = [
            ("a publisher address", "https://feed.example/t.vtt", false, 0),
            ("a publisher address and a generator", "https://feed.example/t.vtt", true, 0),
            ("a generator", nil, true, 0),
            ("an empty address and a generator", "", true, 0),
            ("neither: Ultra is asked, once", nil, false, 1),
            ("an empty address and no generator: Ultra is asked, once", "", false, 1),
        ]
        for row in rows {
            let provider = GateProvider(generator: row.generator ? GateGenerator() : nil, mayExist: [])
            _ = TranscriptButtonGate.isShown(descriptor: Self.descriptor(transcriptURL: row.url), presentation: provider)
            XCTAssertEqual(provider.mayExistCalls, row.lookups, row.name)
        }
    }

    /// The descriptor is not resolved yet: a generator still shows the button (the Mac's rule today), and Ultra cannot be asked.
    func test_buttonGate_withNoDescriptorYet_showsOnlyForAGenerator() {
        let everything = Set([Self.descriptor().id])
        let rows: [(name: String, provider: GateProvider?, shown: Bool)] = [
            ("a generator", GateProvider(generator: GateGenerator(), mayExist: []), true),
            ("no generator", GateProvider(generator: nil, mayExist: []), false),
            ("no generator, though Ultra has a transcript for some episode", GateProvider(generator: nil, mayExist: everything), false),
            ("no provider", nil, false),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptButtonGate.isShown(descriptor: nil, presentation: row.provider), row.shown, row.name)
        }
    }

    func test_buttonGate_followsLiveSpeechAvailability() {
        let generator = GateGenerator(speech: false)
        let provider = GateProvider(generator: generator, mayExist: [])
        XCTAssertFalse(TranscriptButtonGate.isShown(descriptor: Self.descriptor(), presentation: provider),
                       "a generator that cannot transcribe draws no button")
        XCTAssertFalse(TranscriptButtonGate.isShown(descriptor: nil, presentation: provider))
        generator.speechIsAvailable = true
        XCTAssertTrue(TranscriptButtonGate.isShown(descriptor: Self.descriptor(), presentation: provider), "read live, never cached")
        generator.speechIsAvailable = false
        XCTAssertTrue(TranscriptButtonGate.isShown(descriptor: Self.descriptor(transcriptURL: "https://feed.example/t.vtt"), presentation: provider),
                      "a publisher transcript still shows the button")
        let ultra = GateProvider(generator: GateGenerator(speech: false), mayExist: [Self.descriptor().id])
        XCTAssertTrue(TranscriptButtonGate.isShown(descriptor: Self.descriptor(), presentation: ultra), "Ultra is still asked")
        XCTAssertEqual(ultra.mayExistCalls, 1)
    }
}
