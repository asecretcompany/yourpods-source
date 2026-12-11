import XCTest
import SwiftUI
@testable import YourPods

@MainActor
final class TranscriptGenerationEnvironmentTests: XCTestCase {
    func test_generatorDefaultsToNil_andSupportsExplicitInjection() {
        var environment = EnvironmentValues()
        XCTAssertNil(environment.transcriptGenerator)
        let provider = GeneratorStub()
        environment.transcriptGenerator = provider
        XCTAssertTrue(environment.transcriptGenerator === provider)
        environment.transcriptGenerator = nil
        XCTAssertNil(environment.transcriptGenerator)
    }

    func test_compositeIdentity_doesNotCollideAcrossFeeds() throws {
        let first = TranscriptEpisodeID(feedURL: "https://one.example/feed", guid: "shared")
        let second = TranscriptEpisodeID(feedURL: "https://two.example/feed", guid: "shared")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.entityIdentifier, "https://one.example/feed|shared")
        XCTAssertNotEqual(first.entityIdentifier, second.entityIdentifier)
        XCTAssertEqual(try JSONDecoder().decode(TranscriptEpisodeID.self, from: JSONEncoder().encode(first)), first)
    }

    func test_generatedRecord_roundTripsProvenance_andReconstructsTimedPlainText() throws {
        let episode = descriptor()
        let source = DownloadSourceIdentity(podcastURL: episode.id.feedURL, originalAudioURL: episode.audioURL,
                                            fileSizeBytes: 1024, fileModificationTimeMilliseconds: 987654321)
        let item = TranscriptItem(text: "Timed words", start: 3.5, duration: 2.25)
        let record = TranscriptRecord(source: .generatedOnThisMac, episode: episode, createdAt: Date(timeIntervalSince1970: 42),
                                      languageIdentifier: "en-US", cues: [TranscriptCue(item: item)], inputSource: source)
        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(TranscriptRecord.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.source, .generatedOnThisMac)
        XCTAssertEqual(decoded.episode.id, episode.id)
        XCTAssertEqual(decoded.inputSource, source)
        XCTAssertEqual(decoded.cues, [TranscriptCue(text: item.text, start: item.start, duration: item.duration)])
        XCTAssertEqual(decoded.transcript.type, "text/plain")
        XCTAssertEqual(decoded.transcript.items.count, 1)
        XCTAssertEqual(decoded.transcript.items.first?.text, item.text)
        XCTAssertEqual(decoded.transcript.items.first?.end, 5.75)
        let publisher = TranscriptRecord(source: .publisher, episode: episode, createdAt: .distantPast,
                                         languageIdentifier: nil, cues: [])
        XCTAssertNil(publisher.inputSource)
    }

    /// `TranscriptCue` is a stored record (Mac generated and publisher transcripts), so a record written before
    /// speakers existed must still decode, and a cue with no speaker must not grow a `speaker` key.
    func test_transcriptCue_decodesAnOldRecordWithoutSpeaker_andOmitsANilSpeakerWhenEncoding() throws {
        let old = try JSONDecoder().decode(TranscriptCue.self, from: Data(#"{"text":"a","start":0,"duration":1}"#.utf8))
        XCTAssertNil(old.speaker)
        XCTAssertEqual(old, TranscriptCue(text: "a", start: 0, duration: 1))

        let spoken = TranscriptCue(text: "b", start: 1, duration: 2, speaker: "Maya Chen")
        let roundTripped = try JSONDecoder().decode(TranscriptCue.self, from: JSONEncoder().encode(spoken))
        XCTAssertEqual(roundTripped, spoken)
        XCTAssertEqual(roundTripped.speaker, "Maya Chen")
        XCTAssertNotEqual(spoken, TranscriptCue(text: "b", start: 1, duration: 2), "the speaker is part of the cue")

        let encodedKeys = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any]).keys
        XCTAssertEqual(Set(encodedKeys), ["text", "start", "duration"], "a nil speaker encodes no key, not a null")
    }

    func test_transcriptCue_carriesTheSpeakerThroughTheTranscriptItemConversions() {
        let item = TranscriptItem(text: "Hello", start: 3, duration: 2, speaker: "Jack Smith")
        let cue = TranscriptCue(item: item)
        XCTAssertEqual(cue, TranscriptCue(text: "Hello", start: 3, duration: 2, speaker: "Jack Smith"))
        XCTAssertEqual(cue.transcriptItem.speaker, "Jack Smith")
        XCTAssertNil(TranscriptCue(item: TranscriptItem(text: "x", start: 0, duration: 1)).speaker)
        XCTAssertNil(TranscriptCue(text: "x", start: 0, duration: 1).transcriptItem.speaker)
    }

    func test_macScenesInjectOneSharedOptionalPresentationFacade() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let main = try XCTUnwrap(app.range(of: "WindowGroup(id: \"main\") {"))
        let settings = try XCTUnwrap(app.range(of: "Settings {", range: main.upperBound..<app.endIndex))
        let search = try XCTUnwrap(app.range(of: "Window(\"Transcript Search\", id: \"transcript-search\")", range: settings.upperBound..<app.endIndex))
        let captions = try XCTUnwrap(app.range(of: "Window(Text(String(localized: \"captions.title\"", range: search.upperBound..<app.endIndex))
        let captionsEnd = try XCTUnwrap(app.range(of: ".windowLevel(.floating)", range: captions.upperBound..<app.endIndex))
        let injection = ".environment(\\.transcriptPresentation, transcriptPresentation)"
        let generatorInjection = ".environment(\\.transcriptGenerator, transcriptPresentation?.transcriptGenerator)"

        XCTAssertEqual(app[main.upperBound..<settings.lowerBound].components(separatedBy: injection).count - 1, 2,
                       "the main scene must inject the app-retained optional presentation facade twice: for its tree, and again after the MacWindowHost call, which reads it there to seed the export sheet's window")
        XCTAssertEqual(app[settings.upperBound..<search.lowerBound].components(separatedBy: injection).count - 1, 1,
                       "the Settings scene must reuse the same facade so a closed main window cannot disconnect controls")
        XCTAssertEqual(app[main.upperBound..<settings.lowerBound].components(separatedBy: generatorInjection).count - 1, 1)
        XCTAssertEqual(app[settings.upperBound..<search.lowerBound].components(separatedBy: generatorInjection).count - 1, 1)

        let captionsScene = app[captions.upperBound..<captionsEnd.lowerBound]
        XCTAssertEqual(captionsScene.components(separatedBy: injection).count - 1, 1,
                       "the captions scene must independently reuse the app-retained optional presentation facade")
        XCTAssertEqual(captionsScene.components(separatedBy: generatorInjection).count - 1, 1,
                       "captions must expose only the generator owned by that same facade")

        let shared = TranscriptPresentationContext()
        var mainEnvironment = EnvironmentValues()
        var settingsEnvironment = EnvironmentValues()
        mainEnvironment.transcriptPresentation = shared
        settingsEnvironment.transcriptPresentation = shared
        XCTAssertTrue(mainEnvironment.transcriptPresentation === settingsEnvironment.transcriptPresentation,
                      "both scenes route through the same app-owned provider identity")
        mainEnvironment.transcriptGenerator = shared.transcriptGenerator
        settingsEnvironment.transcriptGenerator = shared.transcriptGenerator
        XCTAssertTrue(mainEnvironment.transcriptGenerator === settingsEnvironment.transcriptGenerator,
                      "both scenes expose only the provider owned by that shared facade")
        var captionsEnvironment = EnvironmentValues()
        captionsEnvironment.transcriptPresentation = shared
        captionsEnvironment.transcriptGenerator = shared.transcriptGenerator
        XCTAssertTrue(mainEnvironment.transcriptPresentation === captionsEnvironment.transcriptPresentation,
                      "captions retains the same app-owned facade when the main window is closed")
        XCTAssertTrue(mainEnvironment.transcriptGenerator === captionsEnvironment.transcriptGenerator,
                      "captions exposes the same optional generator owned by the shared facade")
    }

    func test_allTranscriptEntryPointsUseTheSameOptionalFacade_andReaderSupportsEmptyActions() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "YourPods/YourPods/Views/PlayerView.swift",
            "YourPods/YourPods/Views/EpisodeDetailSheet.swift",
            "YourPods/YourPods/Views/Components/NowPlayingBar.swift"
        ]
        for path in files {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains("@Environment(\\.transcriptPresentation)"), "\(path) uses the shared optional reader/composition seam")
            XCTAssertFalse(source.contains(".task(id: playerManager.currentEpisodeGuid)"), "\(path) must not own a GUID-only transcript load")
        }

        let sheet = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/TranscriptListSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("Transcript?"), "the reader can present before a transcript is saved")
        XCTAssertTrue(sheet.contains("Generate Transcript"), "empty content offers explicit manual generation")
    }

    func test_macSettingsRoutesTranscriptionPaneThroughSettingsUnlockContext() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let settings = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacSettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("if pane == .transcription"), "the Mac-only pane has its own Settings route")
        XCTAssertTrue(settings.contains("requestCallback(for: .settingsWindow)"), "transcription unlock actions preserve the Settings window context")
    }

    func test_progressNormalizesUnknownNonfiniteAndOutOfRangeFractions() {
        let cases: [(Double?, Double?)] = [(nil, nil), (.nan, nil), (.infinity, nil), (-.infinity, nil),
                                           (-0.5, 0), (0, 0), (0.25, 0.25), (1, 1), (1.5, 1)]
        for (input, expected) in cases {
            let progress = TranscriptGenerationProgress(phase: .transcribing, fractionCompleted: input, completedAudioSeconds: 12)
            XCTAssertEqual(progress.fractionCompleted, expected, "input: \(String(describing: input))")
            XCTAssertEqual(progress.completedAudioSeconds, 12)
            XCTAssertEqual(progress.phase, .transcribing)
        }
    }

    func test_descriptorPresentationClearsAndFencesSuspendedCompositeResolution() async {
        let state = TranscriptDescriptorPresentationState()
        let first = descriptor(guid: "shared", feed: "https://first.example/feed")
        let second = descriptor(guid: "shared", feed: "https://second.example/feed")
        let third = descriptor(guid: "shared", feed: "https://third.example/feed")
        let firstRequest = TranscriptPresentationRequest(first)
        let secondRequest = TranscriptPresentationRequest(second)
        let thirdRequest = TranscriptPresentationRequest(third)

        await state.resolve(for: firstRequest) { first }
        XCTAssertEqual(state.descriptor(for: firstRequest)?.id, first.id)

        let gate = DescriptorResolutionSuspension()
        let suspendedResolution = Task {
            await state.resolve(for: secondRequest) {
                await gate.pause()
                return second
            }
        }
        await gate.waitUntilEntered()
        XCTAssertNil(state.descriptor(for: secondRequest),
                     "old descriptor must clear before the new composite resolver suspends")

        _ = state.beginResolution(for: thirdRequest)
        await gate.release()
        await suspendedResolution.value
        XCTAssertNil(state.descriptor(for: thirdRequest),
                     "a delayed result for a previous reader request must not publish into the newer identity")

        let canceledRequest = TranscriptPresentationRequest(descriptor(guid: "after-cancel"))
        let canceledGate = DescriptorResolutionSuspension()
        let canceledResolution = Task {
            await state.resolve(for: canceledRequest) {
                await canceledGate.pause()
                return descriptor(guid: "after-cancel")
            }
        }
        await canceledGate.waitUntilEntered()
        canceledResolution.cancel()
        await canceledGate.release()
        await canceledResolution.value
        XCTAssertNil(state.descriptor(for: canceledRequest),
                     "a canceled resolver cannot publish after its caller closes or replaces the reader")
    }

    func test_livePublisherMetadataCanUpdateWithinPlaybackOwnerAndActionsTrackAcceptedSource() async {
        let live = descriptor(transcriptURL: "https://one.example/live.vtt", transcriptType: "text/vtt")
        let refreshed = descriptor(transcriptURL: "https://one.example/refreshed.json", transcriptType: "application/json")
        let queuedMetadata: [(String?, String?)] = [(nil, nil), ("https://one.example/old.vtt", "text/vtt")]

        for (queuedURL, queuedType) in queuedMetadata {
            let queued = descriptor(transcriptURL: queuedURL, transcriptType: queuedType,
                                    includeDefaultPublisherMetadata: false)
            let queuedRequest = TranscriptPresentationRequest(queued)
            let state = TranscriptDescriptorPresentationState()

            await state.resolve(for: queuedRequest) { live }
            XCTAssertEqual(state.descriptor(for: queuedRequest)?.transcriptURL, live.transcriptURL,
                           "authoritative live publisher metadata must replace queued metadata \(String(describing: queuedURL))")
            let liveRequest = TranscriptPresentationRequest(live)
            XCTAssertTrue(state.permitsAction(for: liveRequest, descriptor: live),
                          "actions carry the exact accepted live source, while state retains the queued lifetime key")

            await state.resolve(for: queuedRequest) { refreshed }
            let refreshedRequest = TranscriptPresentationRequest(refreshed)
            XCTAssertFalse(state.permitsAction(for: liveRequest, descriptor: live),
                           "a callback for the previous publisher source is stale after a same-episode refresh")
            XCTAssertFalse(state.permitsAction(for: liveRequest, descriptor: refreshed),
                            "an old callback cannot be paired with a newly published source")
            XCTAssertTrue(state.permitsAction(for: refreshedRequest, descriptor: refreshed))
        }

        let queuedRequest = TranscriptPresentationRequest(
            descriptor(transcriptURL: nil, transcriptType: nil, includeDefaultPublisherMetadata: false))
        let foreignDescriptors = [
            descriptor(feed: "https://other.example/feed", transcriptURL: live.transcriptURL, transcriptType: live.transcriptType),
            descriptor(guid: "different", transcriptURL: live.transcriptURL, transcriptType: live.transcriptType),
            descriptor(audioURL: "https://one.example/alternate.mp3", transcriptURL: live.transcriptURL,
                       transcriptType: live.transcriptType)
        ]
        for foreign in foreignDescriptors {
            let state = TranscriptDescriptorPresentationState()
            await state.resolve(for: queuedRequest) { foreign }
            XCTAssertNil(state.descriptor(for: queuedRequest), "a switched feed, GUID, or audio URL cannot publish")
        }
    }

    func test_playbackSourceIdentityIgnoresPublisherMetadataOnly() {
        let base = TranscriptPresentationRequest(descriptor())
        let publisherChanged = TranscriptPresentationRequest(
            descriptor(transcriptURL: "https://one.example/new.vtt", transcriptType: "text/vtt"))
        let otherFeed = TranscriptPresentationRequest(descriptor(feed: "https://other.example/feed"))
        let otherGuid = TranscriptPresentationRequest(descriptor(guid: "different"))
        let otherAudio = TranscriptPresentationRequest(
            descriptor(audioURL: "https://one.example/alternate.mp3"))

        XCTAssertTrue(base.hasSamePlaybackSource(as: publisherChanged))
        XCTAssertFalse(base.hasSamePlaybackSource(as: otherFeed))
        XCTAssertFalse(base.hasSamePlaybackSource(as: otherGuid))
        XCTAssertFalse(base.hasSamePlaybackSource(as: otherAudio))
    }

    func test_allTranscriptEntryPointsClearAndFenceDisplayedCompositeBeforeAsyncResolution() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "YourPods/YourPods/Views/PlayerView.swift",
            "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
            "YourPods/YourPods/Views/EpisodeDetailSheet.swift"
        ]
        for path in files {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains("TranscriptDescriptorPresentationState()"), "\(path) owns composite presentation state")
            XCTAssertTrue(source.contains("await transcriptDescriptorPresentation.resolve(for: request)"),
                          "\(path) awaits the shared resolver that clears old identity before resolving")
            XCTAssertTrue(source.contains("await resolver.descriptor(for:"), "\(path) resolves live metadata asynchronously")
            XCTAssertTrue(source.contains("permitsAction(for:"), "\(path) fences reader actions to the displayed identity")
        }
    }

    func test_readinessRefreshUsesDownloadGateJobAndLanguageEventsWithoutTranscriptReload() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/TranscriptListSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("TranscriptReadinessEventKey"), "readiness tracks exact readiness inputs")
        XCTAssertTrue(sheet.contains(".task(id: readinessEventKey)"), "readiness changes trigger without playback ticks")
        XCTAssertTrue(sheet.contains("access.updateReadiness(for:"), "event task performs a current, fenced readiness request")
        XCTAssertTrue(sheet.contains(".task(id: loadKey)"), "transcript source loads retain their separate identity")
        XCTAssertTrue(sheet.contains("access.currentKey == loadKey"), "an event task cannot race the initial source load")
        XCTAssertTrue(sheet.contains("downloadManager.settledDownloadRevision"), "download changes use a settled observable revision")
        XCTAssertTrue(sheet.contains("downloadManager.settledSourceRevision"), "provenance changes use the shared settled source boundary")
        XCTAssertTrue(sheet.contains("downloadManager.initializationRevision"), "initialization retries trigger a fresh readiness request")
        let access = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/TranscriptGenerationProviding.swift"), encoding: .utf8)
        for input in ["downloadRevision", "provenanceRevision", "downloadInitializationRevision",
                      "speechIsAvailable", "activeEpisodeID", "languageRevision"] {
            XCTAssertTrue(access.contains("let \(input):"), "readiness event key contains \(input)")
        }
        XCTAssertFalse(access.contains("currentPosition"), "playback ticks do not trigger readiness file checks")
    }

    func test_transcriptDownloadCallbacksUseExactAsyncResolverProjectionAndRecheck() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = [
            "YourPods/YourPods/Views/PlayerView.swift",
            "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
            "YourPods/YourPods/Views/EpisodeDetailSheet.swift"
        ]
        for path in files {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let body = try XCTUnwrap(source.range(of: "private func downloadTranscriptEpisode"))
            let end = try XCTUnwrap(source.range(of: "\n    }", range: body.upperBound..<source.endIndex))
            let method = String(source[body.lowerBound..<end.upperBound])
            XCTAssertTrue(method.contains("transcriptDownloadContext"), "\(path) obtains an immutable exact-feed projection off main")
            XCTAssertTrue(method.contains("await"), "\(path) waits for the resolver projection")
            XCTAssertGreaterThanOrEqual(method.components(separatedBy: "isCurrentTranscriptRequest(request)").count - 1, 2,
                                        "\(path) checks the displayed request before and after the await")
            let predicate = try XCTUnwrap(source.range(of: "private func isCurrentTranscriptRequest"))
            let predicateEnd = try XCTUnwrap(source.range(of: "\n    }", range: predicate.upperBound..<source.endIndex))
            let predicateBody = String(source[predicate.lowerBound..<predicateEnd.upperBound])
            XCTAssertTrue(predicateBody.contains("let lifetimeRequest = transcriptPresentationRequest"),
                          "\(path) retrieves the queued request that owns this presentation lifetime")
            XCTAssertTrue(predicateBody.contains("descriptor(for: lifetimeRequest)"),
                          "\(path) resolves the accepted live descriptor through its lifetime key")
            XCTAssertTrue(predicateBody.contains("lifetimeRequest.hasSamePlaybackSource(as: request)"),
                          "\(path) ties the callback's displayed source to the current feed, GUID, and audio")
            XCTAssertTrue(predicateBody.contains("permitsAction(for:"),
                          "\(path) routes the exact captured live descriptor through the shared action fence")
            XCTAssertFalse(method.contains("episodes(withGuids:"), "\(path) avoids a main-actor whole-table lookup")
        }
    }

    func test_transcriptPickerReflectsLoadedFallbackSourceAndKeepsPreferenceSeparate() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/TranscriptListSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("access.loadedSource"), "picker selection and accessibility value describe the record actually displayed")
        XCTAssertTrue(sheet.contains("selectedSource"), "explicit user preference remains separate from fallback result")
        XCTAssertTrue(sheet.contains(".accessibilityValue("), "VoiceOver announces the effective transcript source")
    }

    func test_transcriptContentReplacementRefreshesExistingSearchEvenWhenFirstCueIDIsStable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/TranscriptListSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("contentRevision"), "same-first-cue replacements still have a content identity")
        XCTAssertTrue(sheet.contains(".onChange(of: access.contentRevision)"), "content replacement recomputes current search matches")
        XCTAssertTrue(sheet.contains("refreshMatches(proxy: proxy)"), "replacement refreshes indices and count for the existing query")
    }

    func test_transcriptGenerationAndSettingsControlsHaveLocalizedVoiceOverNamesAndHints() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/TranscriptListSheet.swift"), encoding: .utf8)
        for key in ["a11y.transcript.generate", "a11y.transcript.cancel", "a11y.transcript.download",
                    "a11y.transcript.downloadAgain", "a11y.transcript.retry"] {
            XCTAssertTrue(sheet.contains(key), "reader action has an explicit localized VoiceOver label: \(key)")
        }
        XCTAssertTrue(sheet.contains(".accessibilityHint(String(localized:"), "reader actions explain their effect")

        let settings = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Transcription/TranscriptionSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("generator.speechIsAvailable"), "Settings reports actual runtime Speech availability")
        XCTAssertTrue(settings.contains(".accessibilityLabel(String(localized:"), "Settings action labels are explicitly localized")
        XCTAssertTrue(settings.contains(".accessibilityHint(String(localized:"), "Settings controls explain their effect")
    }

    // MARK: - The reader: the source switch, the speakers and the caveat

    private static let readerPath = "YourPods/YourPods/Views/Components/TranscriptListSheet.swift"

    private func readerScan() throws -> ReaderScan {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return ReaderScan(try String(contentsOf: root.appendingPathComponent(Self.readerPath), encoding: .utf8))
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    /// Ultra's transcript file is JSON that never changes at its address, so its loader asks for the immutable cache. The reader
    /// builds its access in one place, and no other production code asks for that cache.
    func test_theReader_fetchesUltraOnlyThroughMakeAccess_withTheImmutableCache() throws {
        let reader = try readerScan()
        let built = try XCTUnwrap(reader.text(of: "static func makeAccess()"), "the reader builds its access in `makeAccess()`")
        XCTAssertTrue(built.contains("TranscriptSourceAccess(generator:nil,"), built)
        XCTAssertTrue(built.contains("publisherLoader:{awaitTranscriptService.shared.fetchTranscript(url:$0,type:$1)}"), built)
        XCTAssertTrue(built.contains("ultraLoader:{awaitTranscriptService.shared.fetchTranscript(url:$0,type:\"application/json\",immutable:true)}"), built)
        let all = reader.squeezedAll
        XCTAssertEqual(occurrences(of: "TranscriptSourceAccess(", in: all), 1, "the access is built nowhere else")
        XCTAssertEqual(occurrences(of: "ultraLoader:", in: all), 1)
        XCTAssertEqual(occurrences(of: "immutable:true", in: all), 1)
        XCTAssertTrue(all.contains("_access=State(initialValue:Self.makeAccess())"), "the initialiser goes through the one builder")

        for source in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) where source.path != Self.readerPath {
            let code = String(SourceScanning.masked(source.text)).filter { !$0.isWhitespace }
            XCTAssertFalse(code.contains("immutable:true"), "\(source.path) asks for the immutable cache: only Ultra's reader may")
        }
    }

    /// `prepareUltraFiles` reads Ultra's results when the store holds none, and the store keeps no negative cache, so a
    /// not-unlocked episode sends its request again on every call. The reader's load task is its one caller: once per key, before
    /// the load, with the inputs read again so a URL `prepare` just loaded is used without waiting for the key to change.
    func test_theReader_preparesUltraFiles_beforeItLoads_andReadsTheInputsAgain() throws {
        let reader = try readerScan()
        let task = try XCTUnwrap(reader.text(of: ".task(id: loadKey)"), "the load task")
        let prepare = try XCTUnwrap(task.range(of: #"await[A-Za-z]+\?\.prepareUltraFiles\(for:episode\)"#, options: .regularExpression),
                                    "the task awaits the provider's prepare for the episode: \(task)")
        let afterPrepare = task[prepare.upperBound...]
        let cancelled = try XCTUnwrap(afterPrepare.range(of: "guard!Task.isCancelledelse{return}"),
                                      "prepare may restart the task, so a cancelled first run ends here")
        let reread = try XCTUnwrap(afterPrepare.range(of: "transcriptSourceInputs(for:episode)"), "the inputs are read again after prepare")
        let load = try XCTUnwrap(afterPrepare.range(of: "access.load("), "the task loads")
        XCTAssertLessThan(try XCTUnwrap(task.range(of: "access.setGenerator(")).lowerBound, prepare.lowerBound, "setGenerator comes first")
        XCTAssertLessThan(cancelled.upperBound, reread.lowerBound, "the cancellation check comes before the re-read")
        XCTAssertLessThan(reread.upperBound, load.lowerBound, "the re-read comes before the load")
        let call = String(afterPrepare[load.lowerBound...].prefix(400))
        XCTAssertTrue(call.contains("inputs:inputs"), "the load gets the re-read inputs: \(call)")
        XCTAssertTrue(call.contains("selectedSource:nil"), "the old record-source pick no longer decides: \(call)")

        // The one caller in production code: nothing else reads Ultra's results on the reader's behalf.
        var callers: [String] = []
        for source in try SourceScanning.swiftSources(under: ["YourPods/YourPods"]) {
            let hits = occurrences(of: ".prepareUltraFiles(for:", in: String(SourceScanning.masked(source.text)))
            if hits > 0 { callers.append("\(source.path) x\(hits)") }
        }
        XCTAssertEqual(callers, ["\(Self.readerPath) x1"])
    }

    /// The reader re-renders on every playback tick (review #7). The inputs come from a `TrackedValue` that recomputes only when
    /// something it read changes; `body`, the load key and the pick read its stored `value`.
    func test_theReader_neverComputesSourceInputsPerRender() throws {
        let reader = try readerScan()
        let all = reader.squeezedAll
        XCTAssertEqual(occurrences(of: "transcriptSourceInputs(for:", in: all), 3, "one in the tracked closure, two in the load task: the first-load hold and the re-read after `prepareUltraFiles`")
        XCTAssertEqual(occurrences(of: "sourceInputs.track{", in: all), 1, "the tracked closure is written once, in the helper")
        XCTAssertEqual(occurrences(of: "trackSourceInputs()", in: all), 3, "the helper and its two callers: the episode change and the appearance")
        for neverPerRender in ["ultraTranscriptMayExist", "ultraLookup", "prepareUltraFiles(for:episode)"] {
            XCTAssertEqual(occurrences(of: neverPerRender, in: all), neverPerRender.hasPrefix("prepare") ? 1 : 0,
                           "the reader asks Ultra nothing per render: `\(neverPerRender)`")
        }
        XCTAssertTrue(all.contains("@StateprivatevarsourceInputs=TrackedValue<TranscriptSourceInputs>()"), "the inputs are held in a tracked value")
        // The length Ultra measured is read the same way: once in the helper, held in a tracked value, and `body` reads the stored value
        // (`test_theReader_looksUpTheMeasuredLengthOnlyInTheTrackingHelper`).
        XCTAssertEqual(occurrences(of: "ultraMeasuredDuration(for:", in: all), 1, "the measured length is looked up in the tracked closure alone")
        XCTAssertEqual(occurrences(of: "ultraMeasured.track{", in: all), 1, "the tracked closure is written once, in the helper")
        XCTAssertTrue(all.contains("@StateprivatevarultraMeasured=TrackedValue<Int>()"), "the measured length is held in a tracked value")

        let tracked = try XCTUnwrap(reader.text(of: "sourceInputs.track {"), "the tracked closure")
        XCTAssertEqual(tracked, "[presentation=transcriptPresentation,episode]inepisode.flatMap{presentation?.transcriptSourceInputs(for:$0)}",
                       "the closure captures the provider and the descriptor by value, never the view or its state, and is the whole computation")
        let measured = try XCTUnwrap(reader.text(of: "ultraMeasured.track {"), "the measured length's tracked closure")
        XCTAssertEqual(measured, "[presentation=transcriptPresentation,episode]inepisode.flatMap{presentation?.ultraMeasuredDuration(for:$0)}",
                       "the same shape: the provider and the descriptor by value, and the lookup is the whole computation")
        // The thumbs' target is read the same way: once in the helper, held in a tracked value.
        XCTAssertEqual(occurrences(of: "ultraRatingTarget(for:", in: all), 1, "the thumbs' target is looked up in the tracked closure alone")
        XCTAssertEqual(occurrences(of: "ultraRatingTarget.track{", in: all), 1, "the tracked closure is written once, in the helper")
        XCTAssertTrue(all.contains("@StateprivatevarultraRatingTarget=TrackedValue<UltraVoteTarget>()"), "the target is held in a tracked value")
        let rated = try XCTUnwrap(reader.text(of: "ultraRatingTarget.track {"), "the thumbs' tracked closure")
        XCTAssertEqual(rated, "[presentation=transcriptPresentation,episode]inepisode.flatMap{presentation?.ultraRatingTarget(for:$0)}",
                       "the same shape: the provider and the descriptor by value, and the lookup is the whole computation")
        XCTAssertEqual(reader.text(of: "private func trackSourceInputs()"), "sourceInputs.track{\(tracked)}ultraMeasured.track{\(measured)}ultraRatingTarget.track{\(rated)}",
                       "the helper is the three tracked calls and nothing else")
        let task = try XCTUnwrap(reader.text(of: ".task(id: loadKey)"))
        XCTAssertEqual(occurrences(of: "transcriptSourceInputs(for:", in: task), 2, "the first-load hold and the re-read after `prepareUltraFiles`; never a render")

        let body = try XCTUnwrap(reader.body(of: "var body: some View"))
        let change = try XCTUnwrap(reader.text(of: ".onChange(of: episodePresentationRequest, initial: true)", in: body),
                                   "tracking starts on appear and restarts when the episode changes")
        XCTAssertTrue(change.hasSuffix("trackSourceInputs()"), change)
        // A Mac reader window that disappears and comes back keeps nil inputs (`stop()` cleared them) and `initial: true` does not run
        // again, so a later pick would do nothing. Appearing restarts the tracking when the inputs are gone.
        var restart: String?
        var searchFrom = body.lowerBound
        while restart == nil, searchFrom < body.upperBound,
              let appear = reader.body(of: ".onAppear", in: searchFrom..<body.upperBound) {
            if reader.squeezed(appear).contains("isExportVisible=true") { restart = reader.squeezed(appear) }
            searchFrom = appear.upperBound
        }
        let appeared = try XCTUnwrap(restart, "the sheet's own `.onAppear` (the one that marks the export visible)")
        XCTAssertTrue(appeared.contains("ifsourceInputs.value==nil{trackSourceInputs()}"), "appearing restarts tracking when the inputs are gone: \(appeared)")
        let disappear = try XCTUnwrap(reader.text(of: ".onDisappear", in: body))
        XCTAssertTrue(disappear.contains("sourceInputs.stop()"), "the observation ends with the sheet: \(disappear)")
        XCTAssertTrue(disappear.contains("ultraMeasured.stop()"), "and so does the measured length's: \(disappear)")
        XCTAssertTrue(disappear.contains("ultraRatingTarget.stop()"), "and so does the thumbs' target: \(disappear)")

        let key = try XCTUnwrap(reader.text(of: "private var loadKey"))
        XCTAssertTrue(key.contains("selectedSource:nil,inputs:sourceInputs.value"), "the key carries the tracked inputs: \(key)")
        XCTAssertEqual(reader.text(of: "private var selectedSource"), "sourceInputs.value?.episodeChoice")
    }

    /// The first `body` builds the load key before the appearing `track` has run, so the key's inputs are nil and the very next update
    /// re-keys the task. The first run holds when its key had none and the provider now answers: the restart is
    /// guaranteed, and loading would only cost a fetch that is cancelled at once. A provider that answers nil never re-keys, so that
    /// run must load.
    func test_waitsForTrackedInputs_onlyWhenTheKeyHasNoneAndTheProviderAnswers() {
        let held = TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: "ultra", ultraURL: nil)
        let moved = TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: "publisher", ultraURL: nil)
        let table: [(keyed: TranscriptSourceInputs?, provider: TranscriptSourceInputs?, waits: Bool, why: String)] = [
            (nil, nil, false, "no inputs anywhere: a conformer with no lookup never re-keys, so its first run loads"),
            (nil, held, true, "the key was built before the tracking ran and the provider answers now: the re-key is coming"),
            (held, held, false, "the key already carries the inputs"),
            (held, moved, false, "the inputs moved after a keyed run: the narrow guard stays out (a general one strands an A to B to A reader)"),
            (held, nil, false, "the provider stopped answering: not this guard's case")
        ]
        for row in table {
            XCTAssertEqual(TranscriptListSheet.waitsForTrackedInputs(keyed: row.keyed, provider: row.provider), row.waits, row.why)
        }
    }

    /// The hold is only worth anything if it sees the inputs the key was built with (a live read inside the task is already
    /// non-nil), and if it runs before the first thing that costs a request (`prepareUltraFiles`, then `access.load`).
    func test_theReaderTask_capturesItsKeyedInputs_andWaitsBeforePreparing() throws {
        let reader = try readerScan()
        let task = try XCTUnwrap(reader.text(of: ".task(id: loadKey)"), "the reader's load task")
        XCTAssertTrue(task.hasPrefix("[keyedInputs=sourceInputs.value]in"), "the task captures the inputs its key was built with: \(task.prefix(60))")
        let guardAt = try XCTUnwrap(task.range(of: "guardletepisodeelse{return}"), "the task's own episode guard")
        let waitAt = try XCTUnwrap(task.range(of: "ifSelf.waitsForTrackedInputs(keyed:keyedInputs,provider:transcriptPresentation?.transcriptSourceInputs(for:episode)){"),
                                   "the hold reads the keyed inputs and the provider's answer now")
        let prepareAt = try XCTUnwrap(task.range(of: "prepareUltraFiles("), "the preparing call")
        let loadAt = try XCTUnwrap(task.range(of: "access.load("), "the load")
        XCTAssertLessThanOrEqual(guardAt.upperBound, waitAt.lowerBound, "the hold follows the episode guard")
        XCTAssertLessThan(waitAt.upperBound, prepareAt.lowerBound, "and runs before `prepareUltraFiles`")
        XCTAssertLessThan(waitAt.upperBound, loadAt.lowerBound, "and before `access.load`")
        let held = String(task[waitAt.upperBound...].prefix { $0 != "}" })
        XCTAssertTrue(held.hasSuffix("return"), "a hold returns; it does not fall through: \(held)")
        XCTAssertTrue(held.contains("logger.debug("), "a guard that fires logs")
    }

    /// The pick is the listener's one-off for this episode: it goes to the store through the provider, which holds it in
    /// memory until relaunch. It writes no setting, so no key syncs and no other episode follows it.
    func test_thePicker_writesTheOneOffPickThroughTheProvider_andNeverASetting() throws {
        let reader = try readerScan()
        let pickerRange = try XCTUnwrap(reader.body(of: "private var sourcePicker"), "the picker")
        let picker = reader.squeezed(pickerRange)
        let setter = try XCTUnwrap(reader.text(of: "set: {", in: pickerRange), "the picker's setter")
        let guardAt = try XCTUnwrap(setter.range(of: "guardletpick,letepisode,pick.ultraSource!=selectedSourceelse{return}"), setter)
        let chooseAt = try XCTUnwrap(setter.range(of: "transcriptPresentation?.chooseUltraSource(pick.ultraSource,kind:.transcript,for:episode)"), setter)
        let accessAt = try XCTUnwrap(setter.range(of: "access.invalidate()"), setter)
        let exportAt = try XCTUnwrap(setter.range(of: "exportController?.invalidate()"), setter)
        XCTAssertLessThanOrEqual(guardAt.upperBound, chooseAt.lowerBound, "the same pick is a no-op")
        XCTAssertLessThanOrEqual(chooseAt.upperBound, accessAt.lowerBound)
        XCTAssertLessThanOrEqual(accessAt.upperBound, exportAt.lowerBound)
        for forbidden in ["settings.", "ultraTranscriptSourceRaw", "sourceSelection", "UserDefaults", "podcastSettings"] {
            XCTAssertFalse(setter.contains(forbidden), "the pick is held in memory by the store, never written as `\(forbidden)`")
        }
        XCTAssertFalse(reader.squeezedAll.contains("TranscriptSourceSelection"), "the old per-episode record-source pick is gone")

        // Drawn only with a choice to make; one tag per source on offer, in the order Ultra, the podcast, this Mac.
        XCTAssertTrue(picker.hasPrefix("ifaccessMatchesEpisode,access.availableSources.count>1{"), picker)
        XCTAssertTrue(picker.contains("Self.sourceOrder.filter{access.availableSources.contains($0)}"), picker)
        XCTAssertTrue(reader.squeezedAll.contains("staticletsourceOrder:[TranscriptReaderSource]=[.ultra,.publisher,.generatedOnThisMac]"),
                      "Ultra, the podcast, then this Mac")
        XCTAssertTrue(picker.contains(".tag(Optional(source))"), picker)
        for title in ["\"ultra.source.ultra\"", "\"FromPodcast\""] {
            XCTAssertTrue(picker.contains(title), "the picker names \(title)")
        }
        // This device's transcript is named by the per-device copy, in the option and in the spoken value.
        XCTAssertTrue(picker.contains("case.generatedOnThisMac:Text(TranscriptDeviceCopy.generatedSource(.current)).tag(Optional(source))"), picker)
        XCTAssertTrue(picker.contains("access.loadedSource==.generatedOnThisMac?TranscriptDeviceCopy.generatedSource(.current):"), picker)
        XCTAssertTrue(picker.contains("get:{access.loadedSource}"), "the picker shows what actually opened, not the pick")

        // VoiceOver: the value names the source that opened; the hint changes shape when Ultra is on offer (all-literal ternaries).
        XCTAssertTrue(picker.contains(".accessibilityValue(String(localized:\"a11y.transcript.source\",defaultValue:\"Transcriptsource:\\(access.loadedSource==.ultra?String(localized:\"ultra.source.ultra\"):"),
                      "the value names Ultra when Ultra opened: \(picker)")
        XCTAssertTrue(picker.contains(".accessibilityHint(access.availableSources.contains(.ultra)?\"a11y.transcript.source.hintUltra\":\"a11y.transcript.source.hint\")"), picker)
    }

    /// An Ultra transcript is AI-made, so it ends with the caveat (web `TranscriptViewer`): the AI sentence, then speakers when the
    /// file names any, then times. The publisher's and this Mac's transcripts carry none.
    func test_theCaveat_endsTheListForAnUltraTranscriptOnly() throws {
        let reader = try readerScan()
        let all = reader.squeezedAll
        XCTAssertEqual(occurrences(of: "UltraCaveatView(", in: all), 1)
        let at = try XCTUnwrap(all.range(of: "UltraCaveatView(times:true,speakers:access.hasSpeakers,approximate:"),
                               "the reader draws the caveat with the speakers flag, and whether the loaded copy's times are approximate")
        XCTAssertTrue(all[..<at.lowerBound].hasSuffix("ifaccessMatchesEpisode&&access.loadedSource==.ultra{"),
                      "only for the Ultra transcript that is on screen for this episode")
        let list = try XCTUnwrap(all.range(of: "ForEach(visibleTranscript.items){item"))
        XCTAssertLessThan(list.upperBound, at.lowerBound, "it ends the list")
    }

    /// The thumbs that rate an Ultra transcript follow its caveat, inside the same Ultra-only branch, from the tracked target;
    /// the row's book comes from the presentation provider, so no presenter seeds it. The transcript is never shown translated here.
    func test_theThumbs_followTheCaveat_fromTheTrackedTarget_withTheProvidersBook() throws {
        let all = try readerScan().squeezedAll
        XCTAssertEqual(occurrences(of: "UltraRatingRow(", in: all), 1)
        XCTAssertEqual(occurrences(of: "ultraVoteBook()", in: all), 1)
        XCTAssertTrue(all.contains("loadedMatches:isPlayingThisEpisode)).padding()iflettarget=ultraRatingTarget.value{UltraRatingRow(target:target,shownLanguage:nil).environment(\\.ultraVotes,transcriptPresentation?.ultraVoteBook()).padding(.horizontal)}}"),
                      "right after the caveat's padding, inside the `accessMatchesEpisode && loadedSource == .ultra` branch")
    }

    /// The `ultraMeasuredDuration(for:` calls in `source` (the reader) outside `trackSourceInputs()`, and the ones inside it.
    private func measuredLookups(in source: String) -> (outside: Int, inside: Int) {
        let scan = ReaderScan(source)
        let inside = occurrences(of: "ultraMeasuredDuration(for:", in: scan.text(of: "private func trackSourceInputs()") ?? "")
        return (occurrences(of: "ultraMeasuredDuration(for:", in: scan.squeezedAll) - inside, inside)
    }

    /// Times are approximate for this copy. The reader re-renders on every playback tick, so the length Ultra
    /// measured is looked up in the tracking helper, held in a `TrackedValue` and read from `value`; the loaded copy's length is the
    /// player's stored one, and "the loaded copy is this episode" is the `timingNotice` computation, lifted so both read one property.
    func test_theReader_looksUpTheMeasuredLengthOnlyInTheTrackingHelper() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let real = try String(contentsOf: root.appendingPathComponent(Self.readerPath), encoding: .utf8)
        let found = measuredLookups(in: real)
        XCTAssertEqual(found.inside, 1, "the helper looks the measured length up")
        XCTAssertEqual(found.outside, 0, "and nothing else in the reader does: not `body`, not a computed property, not a closure")

        // The control: the same count over planted readers that do look it up per render.
        let helper = "private func trackSourceInputs() { ultraMeasured.track { x?.ultraMeasuredDuration(for: $0) } }\n"
        let planted: [(name: String, source: String, outside: Int)] = [
            ("the helper alone", "struct R { \(helper) var body: some View { Text(\"x\") } }", 0),
            ("body asks", "struct R { \(helper) var body: some View { let m = presentation?.ultraMeasuredDuration(for: e) } }", 1),
            ("a computed property asks", "struct R { \(helper) private var measured: Int? { presentation?.ultraMeasuredDuration(for: e) } }", 1),
            ("a comment does not ask", "struct R { \(helper) // ultraMeasuredDuration(for: e)\n }", 0),
            ("the helper is gone", "struct R { var body: some View { let m = presentation?.ultraMeasuredDuration(for: e) } }", 1),
        ]
        for row in planted {
            XCTAssertEqual(measuredLookups(in: row.source).outside, row.outside, row.name)
        }
        XCTAssertEqual(measuredLookups(in: planted[0].source).inside, 1, "the control sees the helper's lookup, so a count of zero would be a scan that stopped matching")

        let reader = ReaderScan(real)
        let all = reader.squeezedAll
        let caveat = try XCTUnwrap(all.range(of: "UltraCaveatView(times:true,speakers:access.hasSpeakers,approximate:"))
        let arguments = String(all[caveat.upperBound...].prefix(160))
        XCTAssertTrue(arguments.hasPrefix("UltraTimelineShift.isShifted(loadedDuration:playerManager.currentDuration,"
                                          + "measuredDurationSec:ultraMeasured.value,loadedMatches:isPlayingThisEpisode)"),
                      "the caveat compares the player's loaded length with the tracked one: \(arguments)")

        let property = try XCTUnwrap(reader.text(of: "private var isPlayingThisEpisode"), "the lifted computation")
        XCTAssertTrue(property.contains("currentPlaybackPresentationRequest.map"), property)
        XCTAssertTrue(property.contains("episodePresentationRequest?.hasSamePlaybackSource(as:$0)??false"), property)
        let notice = try XCTUnwrap(reader.text(of: "private func timingNotice(for"))
        XCTAssertTrue(notice.contains("isPlayingThisEpisode:isPlayingThisEpisode"), "the notice reads the same property: \(notice)")
    }

    /// One paragraph in the web's order (`UltraCaveat`): the AI sentence, the speakers sentence when the file names speakers, then times.
    func test_theCaveatText_joinsTheAISentence_thenTheSpeakers_thenTheTimes() {
        let ai = "Ultra features are made by AI and not human reviewed. Names and details can be wrong."
        let speakers = "Speaker labels can be wrong, and some voices are unnamed."
        let times = "Times may be a few seconds off where ads are inserted."
        let rows: [(times: Bool, speakers: Bool, expected: String)] = [
            (false, false, ai), (true, false, "\(ai) \(times)"), (false, true, "\(ai) \(speakers)"), (true, true, "\(ai) \(speakers) \(times)"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsCopy.caveat(times: row.times, speakers: row.speakers), row.expected,
                           "times \(row.times), speakers \(row.speakers)")
        }
        XCTAssertEqual(UltraResultsCopy.caveat(times: true), "\(ai) \(times)", "the older call sites keep their meaning")
    }

    /// A line's speaker is spoken with every line, not only where the name is drawn (the name is drawn where the speaker changes).
    func test_cueAccessibilityLabel_namesTheSpeaker_whenThereIsOne() {
        let rows: [(speaker: String?, expected: String)] = [
            ("Ann", "1:05, Ann: Hello there"),
            ("Dr. Ann Lee", "1:05, Dr. Ann Lee: Hello there"),
            (nil, "1:05, Hello there"),
            ("", "1:05, Hello there"),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptListSheet.cueAccessibilityLabel(time: "1:05", speaker: row.speaker, text: "Hello there"),
                           row.expected, "speaker \(row.speaker ?? "nil")")
        }
    }

    func test_theRow_drawsTheSpeakerAboveTheText_andIsLabelledThroughTheOneProducer() throws {
        let reader = try readerScan()
        let row = try XCTUnwrap(reader.text(of: "private func transcriptRow("), "the row")
        let name = try XCTUnwrap(row.range(of: "ifletname=access.speakerLabels[item.id]{"), "the row reads the labels judged when the content was published")
        let text = try XCTUnwrap(row.range(of: "Text(item.text)"))
        XCTAssertLessThan(name.upperBound, text.lowerBound, "the name sits above the line")
        XCTAssertTrue(row[name.upperBound...].hasPrefix("Text(name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)"), row)
        XCTAssertTrue(row.contains(".accessibilityLabel(Self.cueAccessibilityLabel(time:formatTime(item.start),speaker:item.speaker,text:item.text))"), row)
        XCTAssertFalse(row.contains("a11y.transcript.cue\""), "the two cue keys are chosen in the producer, not at the call site")
        let producer = try XCTUnwrap(reader.text(of: "static func cueAccessibilityLabel("), "the producer")
        XCTAssertTrue(producer.contains("a11y.transcript.cueWithSpeaker") && producer.contains("a11y.transcript.cue\""), producer)
    }

    /// `access.currentKey == liveKey` decides whether the export record is the one on screen, so the export context builds its key
    /// with the same inputs the sheet's key carries, read from the tracked value when it is asked (not per tick).
    func test_theExportContext_buildsItsLiveKeyWithTheInputsTheSheetsKeyUses() throws {
        let reader = try readerScan()
        let make = try XCTUnwrap(reader.text(of: "private func makeExportController("), "the export controller")
        let live = try XCTUnwrap(make.range(of: "letliveKey=TranscriptSourceLoadKey("), make)
        let key = String(make[live.lowerBound...].prefix(400))
        XCTAssertTrue(key.contains("selectedSource:nil,inputs:tracked.value"), key)
        XCTAssertTrue(make.contains("lettracked=sourceInputs"), "the controller holds the tracked object and reads it when asked: \(make)")
        XCTAssertFalse(make.contains("sourceSelection"), make)
    }

    func test_theReaderSourceStrings_areInTheCatalog_inEveryLanguage() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("YourPods/YourPods/Localizable.xcstrings"))
        let strings = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        func text(_ key: String, _ locale: String) -> String? {
            let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
            return (entry?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        let positional = try NSRegularExpression(pattern: #"%\d\$@"#)
        func arguments(_ text: String) -> [String] {
            let whole = NSRange(text.startIndex..., in: text)
            return positional.matches(in: text, range: whole).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
        }
        let rows: [(key: String, en: String, sameEverywhere: Bool)] = [
            ("ultra.source.ultra", "Ultra", true),
            ("ultra.caveat.speakers", "Speaker labels can be wrong, and some voices are unnamed.", false),
            ("a11y.transcript.cueWithSpeaker", "%1$@, %2$@: %3$@", true),
            ("a11y.transcript.source.hintUltra", "Choose which version of the transcript to show.", false),
        ]
        for row in rows {
            XCTAssertEqual(text(row.key, "en"), row.en, "\(row.key) (en)")
            for locale in ["de", "es", "fr", "it", "nl"] {
                let value = try XCTUnwrap(text(row.key, locale), "\(row.key) has no \(locale)")
                XCTAssertFalse(value.isEmpty, "\(row.key) (\(locale))")
                XCTAssertEqual(arguments(value), arguments(row.en), "\(row.key) (\(locale)) keeps the positional arguments")
                if row.sameEverywhere { XCTAssertEqual(value, row.en, "\(row.key) (\(locale)) is the same in every language") }
                else { XCTAssertNotEqual(value, row.en, "\(row.key) (\(locale)) is translated") }
            }
        }
    }

    private func descriptor(guid: String = "episode", feed: String = "https://one.example/feed",
                            audioURL: String? = nil, transcriptURL: String? = nil,
                            transcriptType: String? = nil,
                            includeDefaultPublisherMetadata: Bool = true) -> TranscriptEpisodeDescriptor {
        let resolvedTranscriptURL = transcriptURL ?? (includeDefaultPublisherMetadata ? "\(feed)/transcript.vtt" : nil)
        let resolvedTranscriptType = transcriptType ?? (includeDefaultPublisherMetadata ? "text/vtt" : nil)
        return TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: feed, guid: guid),
                                           episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: "en",
                                           audioURL: audioURL ?? "\(feed)/audio.mp3", transcriptURL: resolvedTranscriptURL,
                                           transcriptType: resolvedTranscriptType,
                                           durationSeconds: 30, publishedAt: nil, artworkURL: nil)
    }

    @MainActor
    private final class GeneratorStub: TranscriptGenerating {
        let speechIsAvailable = true
        func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .ready }
        func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? { nil }
        func generate(_ episode: TranscriptEpisodeDescriptor,
                      progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
            Transcript(items: [], type: "text/plain")
        }
        func cancel(episodeID: TranscriptEpisodeID) {}
    }
}

private actor DescriptorResolutionSuspension {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if !released { await withCheckedContinuation { continuation = $0 } }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enterWaiter = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// A source file read for structure: comments blanked in both views, string text blanked in `blank` (so braces and parentheses
/// inside a string cannot unbalance a scan) and kept in `kept` (so a key or a title can be read). Same length, so an index
/// found in one is the index in the other.
private struct ReaderScan {
    let blank: [Character]
    let kept: [Character]

    init(_ source: String) {
        blank = SourceScanning.masked(source)
        kept = SourceScanning.masked(source, keepStrings: true)
    }

    var squeezedAll: String { String(kept).filter { !$0.isWhitespace } }

    /// The range between the braces that open the first `declaration` inside `scope` (the whole file by default): the first `{`
    /// after the declaration's own parentheses close.
    func body(of declaration: String, in scope: Range<Int>? = nil) -> Range<Int>? {
        let window = scope ?? 0..<blank.count
        let slice = Array(blank[window])
        guard let start = SourceScanning.indices(of: declaration, in: slice).first else { return nil }
        var parens = 0
        var index = start
        while index < slice.count {
            let c = slice[index]
            if c == "(" { parens += 1 } else if c == ")" { parens -= 1 }
            if c == "{" && parens <= 0 {
                guard let close = SourceScanning.matching(slice, open: index) else { return nil }
                return (window.lowerBound + index + 1)..<(window.lowerBound + close)
            }
            index += 1
        }
        return nil
    }

    func squeezed(_ range: Range<Int>) -> String { String(kept[range]).filter { !$0.isWhitespace } }

    /// The squeezed text of `declaration`'s body, or nil when it is not there.
    func text(of declaration: String, in scope: Range<Int>? = nil) -> String? {
        body(of: declaration, in: scope).map(squeezed)
    }
}
