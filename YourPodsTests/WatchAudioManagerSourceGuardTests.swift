import XCTest
@testable import YourPods

/// Source scans of `YourPodsWatch/WatchAudioManager.swift`, which no test target compiles (there is no watchOS test
/// target). Each method pins one wiring decision from the 2026-11-10 audit.
final class WatchAudioManagerSourceGuardTests: XCTestCase {
    static func watchSource(_ file: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPodsWatch/\(file)"), encoding: .utf8)
    }

    // MARK: - Transport

    func test_transport_decidesOnIntent_andEachRemoteCommandKeepsItsMeaning() throws {
        let source = try Self.watchSource("WatchAudioManager.swift")
        let toggle = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "togglePlayPause", in: source))
        XCTAssertFalse(toggle.contains("timeControlStatus"), "a buffering stream is not .playing: deciding on it turns Pause into Resume")
        let transport = MainActorLibraryTraversalGuardTests.squeezedCode(of: try XCTUnwrap(
            MainActorLibraryTraversalGuardTests.functionBody(named: "performTransport", in: source)))
        XCTAssertTrue(transport.contains("WatchTransportDecision.effectiveIsPlaying("),
                      "after a system pause the player is .paused while isPlaying stays true: the decision must see that")
        let remote = MainActorLibraryTraversalGuardTests.squeezedCode(of: try XCTUnwrap(
            MainActorLibraryTraversalGuardTests.functionBody(named: "setupRemoteCommands", in: source)))
        XCTAssertTrue(remote.contains("performTransport(.play)"), "playCommand must never pause")
        XCTAssertTrue(remote.contains("performTransport(.pause)"), "pauseCommand must never resume")
        let resume = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "resumePlayback", in: source),
                                   "the resume branch must be its own function")
        XCTAssertTrue(resume.contains("startTimer()"), "resume after pause → inactive → active must restart the 1 Hz timer")
    }

    // MARK: - Seek and stall

    func test_seeksAndTheStallTimeout_keepNowPlayingAndThePhoneInStep() throws {
        let source = try Self.watchSource("WatchAudioManager.swift")
        for marker in ["func seek(by seconds: Double)", "func seek(to seconds: Double)"] {
            let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.blockBody(openedByLineContaining: marker, in: source), marker)
            XCTAssertTrue(body.contains("updateNowPlayingPlaybackState()"), "\(marker): Now Playing keeps the pre-seek elapsed time")
        }
        let stall = MainActorLibraryTraversalGuardTests.squeezedCode(of: try XCTUnwrap(MainActorLibraryTraversalGuardTests.blockBody(
            openedByLineContaining: "Date().timeIntervalSince(start) > maxBufferStallSeconds", in: source)))
        XCTAssertTrue(stall.contains("pausePlayback()"), "the stall timeout must pause like every other pause")
        XCTAssertFalse(stall.contains("p.pause()"), "an inline pause skips Now Playing, the complication and the position push")
    }

    // MARK: - Resume after a paused stall (audit 08.1 follow-up)

    func test_resume_startsANewStallClock() throws {
        let source = try Self.watchSource("WatchAudioManager.swift")
        let resume = MainActorLibraryTraversalGuardTests.squeezedCode(of: try XCTUnwrap(
            MainActorLibraryTraversalGuardTests.functionBody(named: "resumePlayback", in: source)))
        XCTAssertTrue(resume.contains("bufferStallStart=nil"),
                      "a pause during Buffering… leaves the stall stamp set; resuming later must not trip the stall timeout on the first tick")
    }

    // MARK: - Streaming a protected feed

    /// Mirrors `AudioManager.playEpisode`: resolve the redirect chain with the login, then attach the login to the
    /// asset only where `RedirectAuthPolicy` lets it follow that chain. A header on the raw enclosure URL would reach
    /// every cross-host tracking hop (the August 2026 bug). The resolve parks for up to 5 s, so a newer play must win.
    func test_streamingResolvesFirst_andAttachesTheLoginOnlyThroughThePolicy() throws {
        typealias Scan = MainActorLibraryTraversalGuardTests
        let source = try Self.watchSource("WatchAudioManager.swift")
        let playBody = try XCTUnwrap(Scan.functionBody(named: "play", in: source), "play(episode:) not found: re-point this guard")
        let play = Scan.squeezedCode(of: playBody)

        let read = try XCTUnwrap(play.range(of: "Task.detached(operation:{WatchFeedCredentialStore.shared.credential(forFeedUrl:"),
                                 "the stored login is read off main, and only a login turns on resolve-first")
        let resolve = try XCTUnwrap(play.range(of: "urlResolver.resolveUrlIfPossible("),
                                    "a protected stream resolves its redirects first, and must tell a failure from no redirect")
        XCTAssertFalse(play.contains("urlResolver.resolveUrl("),
                       "resolveUrl echoes its input on a failure, which reads as \"no redirect\" and attaches the login")
        XCTAssertTrue(play.contains("letresolvedURL=resolved.flatMap{URL(string:$0)}"),
                      "an unresolved chain is nil, never the requested URL")
        XCTAssertTrue(play.contains("streamingHeaders(credential:credential,requested:url,resolved:resolvedURL)"),
                      "the policy sees nil for an unresolved chain, and nil fails closed")
        // The last check, right before the player. The first one follows the other-host login probe (below).
        let generation = try XCTUnwrap(play.range(of: "guardself.playGeneration==generationelse{", options: .backwards),
                                       "a play that a newer one superseded while it waited must not start")
        let headers = try XCTUnwrap(play.range(of: "WatchAuthPolicy.streamingHeaders("),
                                    "the login rides on the stream only through RedirectAuthPolicy")
        let begin = try XCTUnwrap(play.range(of: "beginPlayback(of:episode,at:streamURL,authHeaders:authHeaders)"),
                                  "the resolved URL and the policy's headers are what plays")
        XCTAssertLessThan(read.lowerBound, resolve.lowerBound, "resolve-first runs only once a login is known")
        XCTAssertLessThan(resolve.lowerBound, generation.lowerBound, "the generation check comes after the resolve's await")
        XCTAssertLessThan(headers.lowerBound, begin.lowerBound)
        // Minor M1: every play waits (the audio session's activation, and the Keychain read even for a public feed), not
        // only a protected stream's resolve. The check sits right before the player, so no play a Stop or a newer play
        // superseded starts, whichever await it was in.
        XCTAssertLessThan(headers.lowerBound, generation.lowerBound, "the check is the last thing before the player")
        XCTAssertLessThan(generation.lowerBound, begin.lowerBound)
        let between = play[generation.upperBound..<begin.lowerBound]
        XCTAssertFalse(between.contains("await"), "nothing suspends between the check and the player")
        XCTAssertEqual(between.components(separatedBy: "}").count - 1, 1,
                       "only the check's own else block stands between it and the player: \(between)")
        // The login probe parks for up to 5 s, and on the asked path the resolve after it sends the
        // login. A play superseded during the probe stops there, before that resolve, not only at the last check.
        let probe = try XCTUnwrap(play.range(of: "loginProbe.probe("), "the other-host login probe")
        let probeCheck = try XCTUnwrap(play.range(of: "guardself.playGeneration==generationelse{"),
                                       "a play superseded during its login probe must stop before the login-carrying resolve")
        XCTAssertLessThan(probe.lowerBound, probeCheck.lowerBound, "the check comes after the probe's await")
        XCTAssertLessThan(probeCheck.lowerBound, resolve.lowerBound, "the check comes before the resolve sends the login")
        if probe.upperBound <= probeCheck.lowerBound {
            XCTAssertFalse(play[probe.upperBound..<probeCheck.lowerBound].contains("await"),
                           "nothing suspends between the probe and its check")
        }
        XCTAssertEqual(play.components(separatedBy: "playGeneration==generation").count - 1, 2,
                       "two checks: one after the login probe, and one before the player for every play")
        XCTAssertTrue(play.contains("playGeneration&+=1"), "every play that reaches the player bumps the generation")
        // M1: a play that bails (battery too low, no audio source) supersedes an earlier play still waiting, too.
        XCTAssertTrue(play.contains("statusText=WatchStatusText.batteryLowplayGeneration&+=1return"),
                      "the low-battery bail supersedes a play still waiting (M1)")
        XCTAssertTrue(play.contains("statusText=WatchStatusText.noAudioSourceplayGeneration&+=1return"),
                      "the no-source bail supersedes a play still waiting (M1)")

        // "Always log when a guard fires", but never the login or the protected URLs. A URL reaches a log line only by
        // interpolation, so those are banned as `\(…`; a reason such as "unresolved" is plain text.
        for line in playBody.components(separatedBy: "\n") where line.contains("logger.") {
            for banned in ["credential", "feedUrl", "\\(url", "\\(resolved", "\\(streamURL", "basicAuthHeader", "username", "password"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned), "a play() log line names \(banned)")
            }
        }

        let beginBody = Scan.squeezedCode(of: try XCTUnwrap(Scan.functionBody(named: "beginPlayback", in: source)))
        XCTAssertTrue(beginBody.contains("AVURLAssetHTTPUserAgentKey"), "the Watch still identifies itself on every stream")
        XCTAssertTrue(beginBody.contains("ifletauthHeaders{options[\"AVURLAssetHTTPHeaderFieldsKey\"]=authHeaders}"),
                      "the login goes on the asset only when the policy returned headers; a public stream's options are unchanged")
    }

    /// Stop ends the intent to play, so a protected stream still resolving (up to 5 s) must not start after
    /// it. Every other end (track end with nothing next, the sleep timer, a player error) goes through stop().
    func test_stop_supersedesAPendingProtectedStream() throws {
        let source = try Self.watchSource("WatchAudioManager.swift")
        let stop = MainActorLibraryTraversalGuardTests.squeezedCode(of: try XCTUnwrap(
            MainActorLibraryTraversalGuardTests.functionBody(named: "stop", in: source), "stop() not found: re-point this guard"))
        XCTAssertTrue(stop.contains("playGeneration&+=1"), "stop() must bump playGeneration, or a Stop during the resolve is undone")
    }
}
