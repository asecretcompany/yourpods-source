import XCTest
@testable import YourPods

/// Source scans of `YourPodsWatch/WatchSessionManager.swift`, which no test target compiles (there is no watchOS test
/// target). Each method pins one wiring decision for password-protected feeds on the Watch.
final class WatchSessionManagerSourceGuardTests: XCTestCase {
    private typealias Scan = MainActorLibraryTraversalGuardTests

    private func source() throws -> String {
        try WatchAudioManagerSourceGuardTests.watchSource("WatchSessionManager.swift")
    }

    /// `text` without comments: whole-line comments are dropped and a trailing ` // …` is cut, so a comment that
    /// names a call or a banned word can neither satisfy nor trip a scan.
    private static func code(of text: String) -> String {
        text.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") { return nil }
            if let comment = line.range(of: " // ") { return String(line[..<comment.lowerBound]) }
            return line
        }.joined(separator: "\n")
    }

    /// The argument text of every call to `callee(` in `code`, read to its matching parenthesis so a call that
    /// wraps across lines is read whole. A declaration (`func callee(`) is not a call.
    private static func callArguments(of callee: String, in code: String) -> [String] {
        var calls: [String] = []
        var searchStart = code.startIndex
        while let open = code.range(of: callee + "(", range: searchStart..<code.endIndex) {
            searchStart = open.upperBound
            let before = code[..<open.lowerBound]
            if before.hasSuffix("func ") { continue }
            if let previous = before.last, previous.isLetter || previous.isNumber || previous == "_" { continue }
            var depth = 1
            var index = open.upperBound
            while index < code.endIndex, depth > 0 {
                if code[index] == "(" { depth += 1 } else if code[index] == ")" { depth -= 1 }
                index = code.index(after: index)
            }
            guard depth == 0 else { break }
            calls.append(String(code[open.upperBound..<code.index(before: index)]))
        }
        return calls
    }

    // MARK: - Receiving the login set

    func test_didReceiveUserInfo_storesCredentialsOffMain() throws {
        let source = try source()
        let body = try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "func session(_ session: WCSession, didReceiveUserInfo", in: source),
            "the Watch must handle transferUserInfo: the iPhone queues its login set there")
        let code = Self.code(of: body)
        XCTAssertTrue(code.contains("WatchWireFormat.decodeFeedCredentials("), "the set is decoded by the shared wire format")
        XCTAssertTrue(code.contains("persistenceQueue"), "the Keychain writes run off the main queue")
        XCTAssertTrue(code.contains("WatchFeedCredentialStore.shared.replaceAll(with:"), "the set goes to the store")
        for line in code.components(separatedBy: "\n") where line.contains("logger") {
            for banned in ["password", "username", "feedUrl", "\\(set)", "\\(set.items)"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned),
                               "a log line names \(banned): log the count and version only")
            }
        }
    }

    /// A "needs your iPhone" failure recorded before the logins landed would otherwise block queue
    /// auto-downloads for the rest of the session, since only a tap clears a failure.
    func test_appliedLoginSet_forgetsNeedsPhoneFailures_onMain() throws {
        let source = try source()
        let body = Self.code(of: try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "func session(_ session: WCSession, didReceiveUserInfo", in: source)))
        let squeezed = Scan.squeezedCode(of: body)
        XCTAssertTrue(squeezed.contains("guardWatchFeedCredentialStore.shared.replaceAll(with:set)else"),
                      "only a set the store applied (not an older one it refused) clears failures")
        XCTAssertTrue(squeezed.contains("DispatchQueue.main.async{self.downloadManager.forgetNeedsPhoneFailures()}"),
                      "failures are main-confined: the clear hops to main")
        let forget = Self.code(of: try XCTUnwrap(Scan.functionBody(named: "forgetNeedsPhoneFailures", in: source),
                                                 "WatchDownloadManager.forgetNeedsPhoneFailures not found"))
        XCTAssertTrue(forget.contains("WatchDownloadHygiene.failuresAfterLoginsArrive("),
                      "which failures are forgotten is decided by the tested helper")
    }

    // MARK: - Answering the challenge

    func test_challengeHandler_decidesThroughWatchAuthPolicy() throws {
        let source = try source()
        let body = try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "didReceive challenge: URLAuthenticationChallenge", in: source),
            "WatchDownloadManager must answer task-level auth challenges")
        let code = Self.code(of: body)
        XCTAssertTrue(code.contains("WatchAuthPolicy.answer("), "every answer is decided through RedirectAuthPolicy")
        // A repeat challenge is refused only when the login that failed is the Watch's current one. URLSession says
        // which login failed in `proposedCredential`; a cached older password must not read as the current one refused.
        let squeezed = Scan.squeezedCode(of: code)
        XCTAssertTrue(squeezed.contains(
            "WatchAuthPolicy.failedLogin(proposedUser:challenge.proposedCredential?.user,proposedPassword:challenge.proposedCredential?.password,current:credential)"),
                      "the failed login is read from the challenge and compared with the current one")
        XCTAssertTrue(squeezed.contains("failedLogin:failedLogin,hasCredential:credential!=nil"),
                      "the policy decides with the failed login as a pure input")
        XCTAssertTrue(code.contains(".forSession"), "the login is kept for the session only")
        XCTAssertFalse(code.contains(".permanent"), "a feed login is never stored by URLSession")
        XCTAssertFalse(code.contains(".cancelAuthenticationChallenge"),
                       "a cancelled challenge ends as URLError.cancelled, which reads as the listener's cancel")
        // The anchor is the enclosure the download started with. `currentRequest` is the hop being challenged,
        // so every challenge host would match it and the foreign-host and downgrade refusals would silently stop.
        XCTAssertTrue(code.contains("originalURL: task.originalRequest?.url"), "the policy's anchor is the original request")
        XCTAssertFalse(code.contains("currentRequest"), "currentRequest is the challenged hop, never the anchor")
        // "Always log when a guard fires": a declined login challenge says why, without naming the host or the feed.
        for reason in ["noFeedKnown", "noLogin", "refusedByPolicy"] {
            XCTAssertTrue(code.contains(reason), "a declined login challenge logs its reason: \(reason)")
        }
        for line in code.components(separatedBy: "\n") where line.contains("logger") {
            for banned in ["space.host", "\\(space", "feedUrl", "username", "password", "\\(credential"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned), "a challenge log line names \(banned)")
            }
        }
    }

    /// Whether a code line sets an `Authorization` header: a header-setting construct that mentions authorization,
    /// or the header name as a string literal (which also catches a multi-line headers dictionary). Case-insensitive.
    private static func setsAuthorizationHeader(_ line: String) -> Bool {
        let lowered = line.lowercased()
        let constructs = ["forhttpheaderfield", "httpadditionalheaders", "addvalue", "setvalue"]
        if constructs.contains(where: lowered.contains), lowered.contains("authorization") { return true }
        return lowered.contains("\"authorization\"")
    }

    func test_authorizationHeaderScan_flagsHeadersOnly() {
        let rows: [(String, Bool)] = [
            (#"request.setValue("Basic x", forHTTPHeaderField: "Authorization")"#, true),
            (#"request.setValue(header, forHTTPHeaderField: "authorization")"#, true),
            (#"request.addValue(header, forHTTPHeaderField: "AUTHORIZATION")"#, true),
            (#"config.httpAdditionalHeaders = ["Authorization": header]"#, true),
            (#"    "authorization": header,"#, true),
            (#"request.setValue(header, forHTTPHeaderField: authorizationHeaderName)"#, true),
            ("let granted = try await center.requestAuthorization(options: [.alert])", false),
            (#"config.httpAdditionalHeaders = ["User-Agent": HTTPUserAgent.thirdParty]"#, false),
            ("request.applyYourPodsUserAgent()", false),
        ]
        for (line, expected) in rows {
            XCTAssertEqual(Self.setsAuthorizationHeader(line), expected, line)
        }
    }

    /// A background session follows redirects without calling the delegate, so a preemptive header could
    /// not be held to `RedirectAuthPolicy` on a redirect. The login goes only through the challenge handler.
    func test_downloads_neverCarryAPreemptiveAuthorizationHeader() throws {
        let offenders = Self.code(of: try source()).components(separatedBy: "\n").filter(Self.setsAuthorizationHeader)
        XCTAssertEqual(offenders, [], "no Watch download sets an Authorization header")
    }

    // MARK: - Checking a protected feed

    func test_checkFeed_passesTheStoredLogin() throws {
        let body = Self.code(of: try XCTUnwrap(Scan.functionBody(named: "checkFeed", in: try source()),
                                               "checkFeed not found: re-point this guard"))
        XCTAssertTrue(Scan.squeezedCode(of: body).contains(
            "Task.detached(operation:{WatchFeedCredentialStore.shared.credential(forFeedUrl:feedUrl)})"),
                      "the Keychain read stays off the main queue (the watchdog)")
        let checks = Self.callArguments(of: "WatchFeedFetcher.check", in: body)
        XCTAssertEqual(checks.count, 1, "checkFeed runs one feed check: re-point this guard")
        for call in checks {
            XCTAssertTrue(Scan.squeezedCode(of: call).contains("credential:credential"),
                          "WatchFeedFetcher.check(\(call)) does not pass the feed's stored login")
        }
    }

    /// The fetcher is the one place a feed check's login becomes a header, and only with the delegate that holds it to
    /// `RedirectAuthPolicy` on every redirect and challenge.
    func test_feedFetcher_sendsTheLoginOnlyWithThePolicyDelegate() throws {
        let fetcher = Self.code(of: try WatchAudioManagerSourceGuardTests.watchSource("WatchFeedFetcher.swift"))
        let squeezed = Scan.squeezedCode(of: fetcher)
        XCTAssertTrue(squeezed.contains("delegate=WatchFeedAuthDelegate(credential:credential)"),
                      "a feed check with a login answers redirects and challenges through the policy delegate")
        XCTAssertTrue(squeezed.contains("session.bytes(for:request,delegate:delegate)"), "the delegate rides on the request")
        XCTAssertTrue(squeezed.contains("WatchFeedCheck.outcome(forStatus:http.statusCode,hadCredential:credential!=nil)"),
                      "a 401/403 after a login the host refused is a failed check, not needs-iPhone")
        let headerLines = fetcher.components(separatedBy: "\n").filter(Self.setsAuthorizationHeader)
        XCTAssertEqual(headerLines.count, 1, "the login becomes a header in one place: \(headerLines)")
        XCTAssertFalse(fetcher.contains("not an HTTPS feed"),
                       "http feeds are fetchable: the refusal is a non-http(s) scheme, an embedded login or no host")
        for line in fetcher.components(separatedBy: "\n") where line.contains("logger.") {
            for banned in ["\\(feedUrl", "\\(url", "\\(credential", "username", "password", "basicAuthHeader"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned), "a feed-check log line names \(banned)")
            }
        }
    }

    // MARK: - Knowing each download's feed

    func test_everyStartDownloadCall_passesAFeedUrl() throws {
        let calls = Self.callArguments(of: "startDownload", in: Self.code(of: try source()))
        XCTAssertGreaterThanOrEqual(calls.count, 3, "processQueue, downloadOnWatch and processAutoDownloads all start downloads")
        for call in calls {
            XCTAssertTrue(call.contains("feedUrl:"), "startDownload(\(call)) does not say which feed the episode is from")
        }
    }

    // MARK: - The iPhone's file first

    /// Every function `body` calls by name that `source` declares, and the ones those call, to `depth` levels.
    private static func calledFunctionBodies(from body: String, in source: String, depth: Int = 2) -> [String: String] {
        var found: [String: String] = [:]
        var frontier = [body]
        for _ in 0..<depth {
            var next: [String] = []
            for text in frontier {
                let names = Set(text.matches(of: /([A-Za-z_][A-Za-z0-9_]*)\(/).map { String($0.1) })
                for name in names where found[name] == nil {
                    guard let callee = Scan.functionBody(named: name, in: source) else { continue }
                    found[name] = code(of: callee)
                    next.append(code(of: callee))
                }
            }
            frontier = next
        }
        return found
    }

    /// WatchConnectivity deletes a received file when `session(_:didReceive:)` returns, so the move happens inside it,
    /// to the name a Watch download uses. The first copy to land wins: an existing file is never replaced.
    func test_receivedFile_isMovedSynchronously_toTheDeterministicName() throws {
        let source = try source()
        let body = Self.code(of: try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "didReceive file: WCSessionFile", in: source),
            "the Watch must receive the iPhone's file transfers"))
        XCTAssertTrue(body.contains("moveItem("), "the file is moved inside the delegate method")
        XCTAssertTrue(body.contains("WatchDownloadHygiene.filename(forEpisodeId:"), "to the deterministic filename")
        XCTAssertFalse(body.contains("DispatchQueue.global"), "an asynchronous move finds the file already deleted")
        XCTAssertFalse(source.contains("handleReceivedFile"), "the old asynchronous receiver is gone")
        XCTAssertTrue(body.contains("fileExists(atPath:"), "a file already there means another copy landed first")
        XCTAssertFalse(body.contains("removeItem("), "first completion wins: a late copy never replaces the file")
        let move = try XCTUnwrap(body.range(of: "moveItem("))
        let complete = try XCTUnwrap(body.range(of: "completePhoneTransfer("), "the receiver records the completion")
        XCTAssertLessThan(move.lowerBound, complete.lowerBound, "recorded only after the file is in place")
        XCTAssertTrue(Scan.squeezedCode(of: body).contains("DispatchQueue.main.async{"), "state changes hop to main")
        for line in body.components(separatedBy: "\n") where line.contains("logger") {
            for banned in ["fileURL", "\\(file", "\\(metadata", "\\(dest", "\\(pending"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned), "a receiver log line names \(banned)")
            }
        }

        let completion = Self.code(of: try XCTUnwrap(Scan.functionBody(named: "completePhoneTransfer", in: source),
                                                     "WatchDownloadManager.completePhoneTransfer not found"))
        // The file supersedes a failure the Watch's own attempt left: the row reads downloaded, not failed.
        for call in ["cancelDownload(episodeId: episodeId)", "recordCompletedDownload(", "completedDownloads.insert(",
                     "onDownloadComplete?(", "endPhoneTransfer(episodeId: episodeId)", "clearFailure(for: episodeId)"] {
            XCTAssertTrue(completion.contains(call), "the iPhone's file completes like a download: \(call)")
        }
    }

    func test_orphanGC_countsPendingPhoneTransfersAsReferenced() throws {
        let body = Self.code(of: try XCTUnwrap(Scan.functionBody(named: "collectOrphanedDownloads", in: try source()),
                                               "collectOrphanedDownloads not found: re-point this guard"))
        let snapshot = try XCTUnwrap(Scan.blockBody(openedByLineContaining: "DispatchQueue.main.sync", in: body),
                                     "the GC reads main-confined state in one main.sync snapshot")
        XCTAssertTrue(Scan.squeezedCode(of: snapshot).contains(
            "self.downloadManager.phoneTransfers.keys.map(WatchDownloadHygiene.filename(forEpisodeId:))"),
                      "a file the iPhone is sending lands under its episode's name; the GC must not take it for an orphan")
    }

    /// WatchConnectivity holds a queued transfer until the devices meet again, so a
    /// pending transfer with the iPhone gone would wait forever: the Watch downloads the episode itself and tells the
    /// iPhone to stop. But watchOS reports the iPhone reachable only while the app is in the foreground, so a background
    /// launch or a lowered wrist reads unreachable with the iPhone right there. Activation, a reachability change and the
    /// app becoming active each ask for one debounced check, which reads the app's state and the iPhone's reach when it
    /// fires; nothing else gives up on the iPhone's file.
    func test_reachabilityLoss_fallsBack_onlyFromTheDebouncedCheck_whileActive() throws {
        let source = try source()
        func body(_ name: String) throws -> String {
            Self.code(of: try XCTUnwrap(Scan.functionBody(named: name, in: source), "\(name) not found"))
        }
        for marker in ["func sessionReachabilityDidChange(_ session: WCSession)",
                       "func session(_ session: WCSession, activationDidCompleteWith"] {
            let callback = Self.code(of: try XCTUnwrap(Scan.blockBody(openedByLineContaining: marker, in: source), marker))
            XCTAssertTrue(callback.contains("self.scheduleReachabilityCheck()"),
                          "\(marker): reachability goes through the debounced check")
            XCTAssertFalse(callback.contains("fallBackFromPhoneTransfers()"),
                           "\(marker): never sweeps itself: a lowered wrist or a background launch reads unreachable")
        }

        // The app becoming active asks too, from an observer `activate()` registers: never `init()` (the crash fix).
        XCTAssertTrue(try body("activate").contains("observeBecomingActive()"), "activate() registers the observer")
        let manager = String(source[try XCTUnwrap(source.range(of: "class WatchSessionManager")).lowerBound...])
        let initBody = Self.code(of: try XCTUnwrap(Scan.blockBody(openedByLineContaining: "override init()", in: manager),
                                                   "WatchSessionManager.init not found"))
        XCTAssertFalse(initBody.contains("observeBecomingActive()"), "never from init(): see the crash fix there")
        let observer = Scan.squeezedCode(of: try body("observeBecomingActive"))
        XCTAssertTrue(observer.contains("WKApplication.didBecomeActiveNotification"), "observes the app becoming active")
        XCTAssertTrue(observer.contains("self?.scheduleReachabilityCheck()"), "and asks for the check")

        // Debounced: a later call replaces an earlier one, and the check waits out the launch blip, then reads the app's
        // state when it fires (main actor), not when it was asked for.
        let schedule = Scan.squeezedCode(of: try body("scheduleReachabilityCheck"))
        XCTAssertTrue(schedule.contains("reachabilityCheck?.cancel()"), "a later trigger replaces a pending check")
        XCTAssertTrue(schedule.contains("Task.sleep(for:.seconds(WatchPhoneTransfer.reachabilitySettleDelay))"),
                      "the check waits out the launch blip")
        XCTAssertTrue(schedule.contains("checkReachability(appActive:WKApplication.shared().applicationState==.active)"),
                      "the app's state is read when the check fires")
        let sleep = try XCTUnwrap(schedule.range(of: "Task.sleep("))
        let read = try XCTUnwrap(schedule.range(of: "WKApplication.shared().applicationState"))
        XCTAssertLessThan(sleep.lowerBound, read.lowerBound, "read after the wait, not before")

        // The check reads the iPhone's reach afresh and sweeps only through the tested predicate.
        let check = Scan.squeezedCode(of: try body("checkReachability"))
        let reach = try XCTUnwrap(check.range(of: "letreachable=WCSession.default.isReachable"), "reach is read when it fires")
        let decide = try XCTUnwrap(check.range(of: "WatchPhoneTransfer.sweepsPendingTransfers(appActive:appActive,phoneReachable:reachable)"),
                                   "only an active app with the iPhone out of reach sweeps")
        let sweep = try XCTUnwrap(check.range(of: "fallBackFromPhoneTransfers()"))
        XCTAssertLessThan(reach.lowerBound, decide.lowerBound)
        XCTAssertLessThan(decide.lowerBound, sweep.lowerBound)
        let code = Self.code(of: source)
        let sweepCalls = code.components(separatedBy: "fallBackFromPhoneTransfers()").count
            - code.components(separatedBy: "func fallBackFromPhoneTransfers()").count
        XCTAssertEqual(sweepCalls, 1, "the debounced check is the only caller of the sweep")

        let fallback = try body("fallBackFromPhoneTransfers")
        XCTAssertTrue(fallback.contains("fallBackToWatchDownload(episodeId: episodeId, sendCancel: true)"),
                      "the sweep tells the iPhone to stop each transfer it falls back from")
        let toWatch = try body("fallBackToWatchDownload")
        XCTAssertTrue(toWatch.contains("WatchPhoneTransfer.cancelCommand") && toWatch.contains("startDownload("),
                      "the fallback starts the Watch's own download and cancels the iPhone's transfer")
    }

    /// A low battery never ends a wait the iPhone may still answer and never sends the cancel, and a
    /// listener's tap that downloads nothing says so. The battery reads fine on a charger.
    func test_lowBattery_keepsThePhoneWait_andATapSaysSo() throws {
        let source = try source()
        func body(_ name: String) throws -> String {
            Self.code(of: try XCTUnwrap(Scan.functionBody(named: name, in: source), "\(name) not found"))
        }
        let battery = Scan.squeezedCode(of: Self.code(of: try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "private var isBatteryTooLow: Bool", in: source))))
        XCTAssertTrue(battery.contains("WatchDownloadHygiene.batteryTooLowForDownload(level:device.batteryLevel,"),
                      "the tested helper decides")
        XCTAssertTrue(battery.contains("charging:device.batteryState==.charging||device.batteryState==.full"),
                      "a charging or full battery is fine")

        let start = Scan.squeezedCode(of: try body("startDownload"))
        let skip = try XCTUnwrap(Scan.blockBody(openedByLineContaining: "if isBatteryTooLow {", in: try body("startDownload")),
                                 "startDownload's battery skip not found")
        let squeezedSkip = Scan.squeezedCode(of: skip)
        XCTAssertTrue(squeezedSkip.contains("WatchDownloadHygiene.batterySkipFailure(userOrigin:origin==.user)"),
                      "a tap's skip records what the row shows; a queue skip records nothing")
        XCTAssertTrue(squeezedSkip.contains("failures[episodeId]=failure"), "the failure is recorded for the row")
        XCTAssertTrue(skip.contains("logger."), "the skip is logged")
        XCTAssertTrue(start.contains("ifisBatteryTooLow{"), "startDownload still skips on a low battery")

        let fallback = Scan.squeezedCode(of: try body("fallBackToWatchDownload"))
        let decide = try XCTUnwrap(fallback.range(of:
            "WatchPhoneTransfer.fallbackAction(phoneStillSending:sendCancel,canDownloadOnWatch:downloadManager.batteryAllowsDownload)"),
                                   "the fallback asks the tested helper whether the battery allows a Watch download")
        let keep = try XCTUnwrap(fallback.range(of: "guardaction!=.keepWaitingelse{"), "a kept wait returns early")
        let end = try XCTUnwrap(fallback.range(of: "endPhoneTransfer("))
        let cancel = try XCTUnwrap(fallback.range(of: "WatchPhoneTransfer.cancelCommand"))
        XCTAssertLessThan(decide.lowerBound, keep.lowerBound)
        XCTAssertLessThan(keep.lowerBound, end.lowerBound, "decided before the wait is ended")
        XCTAssertLessThan(keep.lowerBound, cancel.lowerBound, "decided before the cancel is sent")
        let allows = try XCTUnwrap(Scan.blockBody(openedByLineContaining: "var batteryAllowsDownload: Bool", in: source),
                                   "WatchDownloadManager.batteryAllowsDownload not found")
        XCTAssertTrue(Scan.squeezedCode(of: Self.code(of: allows)).contains("!isBatteryTooLow"),
                      "the fallback reads the same battery check as startDownload")
    }

    /// `didWriteData` arrives for every chunk. The stall clock hears every one; the published progress, which
    /// the player and the queue observe while audio plays, changes only with its rounded percent.
    func test_downloadProgress_publishesOnlyANewRoundedPercent() throws {
        let body = Self.code(of: try XCTUnwrap(Scan.blockBody(
            openedByLineContaining: "didWriteData bytesWritten: Int64", in: try source()), "didWriteData not found"))
        let squeezed = Scan.squeezedCode(of: body)
        let stamp = try XCTUnwrap(squeezed.range(of: "self.lastBytesReceived[episodeId]=Date()"),
                                  "every chunk restarts the stall clock")
        let gate = try XCTUnwrap(squeezed.range(of:
            "guardWatchDownloadHygiene.publishesProgress(previous:self.activeDownloads[episodeId],new:progress)else{return}"),
                                 "only a new rounded percent is published")
        let write = try XCTUnwrap(squeezed.range(of: "self.activeDownloads[episodeId]=progress"))
        XCTAssertLessThan(stamp.lowerBound, gate.lowerBound, "the stall clock is stamped before the gate, for every chunk")
        XCTAssertLessThan(gate.lowerBound, write.lowerBound)
    }

    /// A stall is not the listener's cancel. The row must say the download failed, with a retry, rather than
    /// fall back to "Download".
    func test_aStalledDownload_isRecordedAsFailed() throws {
        let timer = Scan.squeezedCode(of: Self.code(of: try XCTUnwrap(
            Scan.functionBody(named: "startStallTimer", in: try source()), "startStallTimer not found")))
        let cancel = try XCTUnwrap(timer.range(of: "self.cancelDownload(episodeId:episodeId)"))
        let record = try XCTUnwrap(timer.range(of: "self.failures[episodeId]=.failed"), "a stall records a failure")
        XCTAssertLessThan(cancel.lowerBound, record.lowerBound, "recorded after the cancel, which clears nothing it sets")
    }

    /// A file already in WatchConnectivity's inbox can land after the listener cancelled the episode or deleted
    /// its download. Kept, it would come back. It is discarded when nothing on the Watch wants it, and only a copy this
    /// receiver moved is ever deleted: a file already there is a download that recorded itself.
    func test_anUnwantedPhoneFile_isDiscarded_andOnlyItsOwnCopy() throws {
        let source = try source()
        let receiver = Scan.squeezedCode(of: Self.code(of: try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "didReceive file: WCSessionFile", in: source))))
        let wanted = try XCTUnwrap(receiver.range(of: "guardself.wantsPhoneFile(episodeId:episodeId)else{"),
                                   "the receiver asks whether anything still wants the file")
        let complete = try XCTUnwrap(receiver.range(of: "completePhoneTransfer("))
        XCTAssertLessThan(wanted.lowerBound, complete.lowerBound, "decided before the file is recorded")
        XCTAssertTrue(receiver.contains("self.discardUnwantedPhoneFile(episodeId:episodeId,at:destination,moved:moved)"),
                      "an unwanted file goes to the discard, which knows whether this receiver moved it")
        XCTAssertTrue(receiver.contains("moved=true") && receiver.contains("moved=false"),
                      "the receiver records whether the file at the destination is its own copy")

        let wants = Scan.squeezedCode(of: Self.code(of: try XCTUnwrap(Scan.functionBody(named: "wantsPhoneFile", in: source))))
        XCTAssertTrue(wants.contains("WatchPhoneTransfer.keepsArrivingFile("), "the tested helper decides")
        for input in ["pending:downloadManager.isAwaitingPhone(episodeId:episodeId)",
                      "asking:isAskingPhone(episodeId:episodeId)",
                      "downloading:downloadManager.activeDownloads[episodeId]!=nil",
                      "queued:downloadManager.isQueued(episodeId:episodeId)",
                      "failed:downloadManager.failures[episodeId]!=nil"] {
            XCTAssertTrue(wants.contains(input), "wantsPhoneFile feeds \(input)")
        }

        let discard = Scan.squeezedCode(of: Self.code(of: try XCTUnwrap(
            Scan.functionBody(named: "discardUnwantedPhoneFile", in: source))))
        let guardMoved = try XCTUnwrap(discard.range(of: "guardmoved,!downloadManager.completedDownloads.contains(episodeId)else{"),
                                       "only this receiver's own copy, and only while no download recorded that name")
        let remove = try XCTUnwrap(discard.range(of: "removeItem(at:destination)"))
        XCTAssertLessThan(guardMoved.lowerBound, remove.lowerBound)
        XCTAssertFalse(discard.contains("completePhoneTransfer(") || discard.contains("recordCompletedDownload("),
                       "a discarded file is never recorded")
    }

    /// The wiring that the pure decisions in `WatchPhoneTransfer` rely on: taps and queue auto-downloads ask the iPhone
    /// first without bypassing the failure memory, the auto-download check knows a pending transfer, and the
    /// iPhone's durable failure notice falls back without a cancel (the iPhone already gave up).
    func test_downloads_askTheIPhoneFirst_withoutBypassingFailures() throws {
        let source = try source()
        func body(_ name: String) throws -> String {
            Self.code(of: try XCTUnwrap(Scan.functionBody(named: name, in: source), "\(name) not found"))
        }

        let tap = try body("downloadOnWatch")
        let clear = try XCTUnwrap(tap.range(of: "clearFailure(for: episode.id)"), "a tap always retries")
        let tapRequest = try XCTUnwrap(tap.range(of: "requestEpisode(episode, origin: .user)"), "a tap asks the iPhone first")
        XCTAssertLessThan(clear.lowerBound, tapRequest.lowerBound)
        XCTAssertFalse(tap.contains("startDownload("), "a tap goes through requestEpisode")

        let auto = try body("processAutoDownloads")
        XCTAssertTrue(auto.contains("failedThisSession: downloadManager.failedDownloads.contains(id)"),
                      "a failed episode is not retried on every queue push")
        XCTAssertTrue(auto.contains("awaitingPhone: downloadManager.isAwaitingPhone(episodeId: id)"),
                      "an episode the iPhone is sending is not downloaded again")
        let check = try XCTUnwrap(auto.range(of: "WatchDownloadHygiene.shouldStartAutoDownload("))
        let autoRequest = try XCTUnwrap(auto.range(of: "requestEpisode("), "queue auto-downloads ask the iPhone first")
        XCTAssertLessThan(check.lowerBound, autoRequest.lowerBound)
        XCTAssertFalse(auto.contains("startDownload("), "queue auto-downloads go through requestEpisode")

        let request = try body("requestEpisode")
        for call in ["WatchPhoneTransfer.requestCommand", "WatchPhoneTransfer.decision(forReply:",
                     "WatchPhoneTransfer.replyTimeout", "isReachable"] {
            XCTAssertTrue(request.contains(call), "requestEpisode: \(call)")
        }
        // The answer, the error and the timeout each settle the request; only the first one acts, matched by its token
        // so a stale timer can't settle a later request for the same episode.
        let settle = try body("settlePhoneRequest")
        XCTAssertTrue(settle.contains("request.token == token"), "a request is settled once, by its own token")
        XCTAssertTrue(settle.contains("beginPhoneTransfer(") && settle.contains("startDownload("),
                      "\"transferring\" waits for the iPhone; anything else downloads on the Watch")
        // What to do is the tested `settleAction`, fed whether the file landed during THIS request. A "transferring"
        // that settles with the iPhone out of reach waits, and asks for the reachability check, which alone gives up on
        // the iPhone: a lowered wrist reads out of reach too.
        let squeezedSettle = Scan.squeezedCode(of: settle)
        XCTAssertTrue(squeezedSettle.contains(
            "WatchPhoneTransfer.settleAction(decision:decision,fileLanded:request.fileLanded)"),
                      "the settle decision is the tested helper, on this request's own facts")
        XCTAssertTrue(squeezedSettle.contains(
            "case.awaitPhone:downloadManager.beginPhoneTransfer(episodeId:episodeId,pending:pending)if!isPhoneReachable{scheduleReachabilityCheck()}"),
                      "a wait that starts out of reach is left to the debounced check")
        XCTAssertEqual(settle.components(separatedBy: "WatchPhoneTransfer.cancelCommand").count - 1, 1,
                       "settle cancels only a late transferring; giving up on a wait is the check's")
        XCTAssertFalse(settle.contains("completedDownloads"),
                       "completed at some point this session is not 'landed during this request' (Important 1)")
        // A late "transferring" started a transfer nothing tracks; the iPhone is told to stop it.
        XCTAssertTrue(settle.contains("WatchPhoneTransfer.lateAnswerSendsCancel(decision)")
                      && settle.contains("WatchPhoneTransfer.cancelCommand"), "a late transferring sends the cancel")
        for line in request.components(separatedBy: "\n") where line.contains("logger") {
            for banned in ["\\(url", "streamUrl", "feedUrl", "\\(pending", "\\(reply", "\\(episode)"] {
                XCTAssertFalse(line.localizedCaseInsensitiveContains(banned), "a request log line names \(banned)")
            }
        }

        let userInfo = Scan.squeezedCode(of: Self.code(of: try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "func session(_ session: WCSession, didReceiveUserInfo", in: source))))
        XCTAssertTrue(userInfo.contains("WatchPhoneTransfer.failedCommand"), "the iPhone's failure notice is handled")
        XCTAssertTrue(userInfo.contains("self.fallBackToWatchDownload(episodeId:episodeId,sendCancel:false)"),
                      "it falls back on main, with nothing to cancel")

        // The listener's cancel, and a queue episode leaving the queue, end the pending transfer and tell the iPhone.
        for name in ["cancelOnWatchDownload", "handleQueueUpdate"] {
            let callees = Self.calledFunctionBodies(from: try body(name), in: source)
            XCTAssertTrue(callees.values.contains { $0.contains("endPhoneTransfer(") && $0.contains("WatchPhoneTransfer.cancelCommand") },
                          "\(name) must end the pending transfer and send the cancel")
        }
        XCTAssertTrue(try body("handleQueueUpdate").contains("WatchPhoneTransfer.transfersToAbandon("),
                      "which transfers a queue change abandons is decided by the tested helper")
        let abandon = Self.callArguments(of: "WatchPhoneTransfer.transfersToAbandon", in: try body("handleQueueUpdate"))
        XCTAssertTrue(abandon.contains { $0.contains("phoneRequestsInFlight") },
                      "a queue request still out for an episode that left the queue is abandoned too")
    }

    /// First completion wins, and no ordering of the iPhone's file, its reply and its failure notice leaves the Watch
    /// waiting or a stale "From iPhone" behind.
    func test_firstCompletionWins_andNoOrderingStrandsAWait() throws {
        let source = try source()
        func body(_ name: String) throws -> String {
            Self.code(of: try XCTUnwrap(Scan.functionBody(named: name, in: source), "\(name) not found"))
        }

        // A file already there is recorded and linked like a completion, so a tap on a library row whose queue
        // download is already on the Watch ends downloaded. Only a missing id and a failed move end without one.
        let receiver = Self.code(of: try XCTUnwrap(
            Scan.blockBody(openedByLineContaining: "didReceive file: WCSessionFile", in: source)))
        XCTAssertEqual(receiver.components(separatedBy: "return").count - 1, 3,
                       "only a missing episode id, a failed move and a file nothing wants end the receiver without recording the completion")

        // The file can outrun its own "transferring" (or a timeout): every completion, the iPhone's or the Watch's, marks
        // a request still out for that episode, and settle reads that mark.
        let completionHandler = Scan.squeezedCode(of: try body("setupDownloadHandler"))
        XCTAssertTrue(completionHandler.contains("self?.phoneRequestsInFlight[episodeId]?.fileLanded=true"),
                      "a file landing marks the request still out for its episode")

        // The failure notice can outrun its own "transferring": the fallback takes the request still in flight.
        let fallback = try body("fallBackToWatchDownload")
        XCTAssertTrue(fallback.contains("phoneRequestsInFlight.removeValue(forKey: episodeId)")
                      && fallback.contains("downloadManager.phoneTransfers[episodeId] ?? inFlight"),
                      "a failure notice that beats its reply still falls back")

        // The Watch's own download landing first ends a pending transfer, and a phone file landing first cancels the
        // Watch's download, queued ones too.
        let finished = try XCTUnwrap(Scan.blockBody(openedByLineContaining: "didFinishDownloadingTo location: URL)", in: source))
        XCTAssertTrue(Self.code(of: finished).contains("self.endPhoneTransfer(episodeId: episodeId)"),
                      "a Watch download that lands first ends the pending transfer")
        XCTAssertTrue(try body("cancelDownload").contains("downloadQueue.removeAll { $0.episodeId == episodeId }"),
                      "a cancel also drops a download waiting its turn, or it starts later anyway")
    }

    /// `maxConcurrentDownloads` is 1, so a second download waits in `downloadQueue`. That wait is published, so
    /// its row shows a download, and no tap or queue push asks the iPhone for it again.
    func test_aDownloadWaitingItsTurn_isPublished_andNeverReRequested() throws {
        let source = try source()
        func body(_ name: String) throws -> String {
            Self.code(of: try XCTUnwrap(Scan.functionBody(named: name, in: source), "\(name) not found"))
        }
        let code = Scan.squeezedCode(of: Self.code(of: source))

        // The published set follows the queue on every mutation, because the queue's own didSet writes it.
        XCTAssertTrue(code.contains("@Publishedprivate(set)varqueuedDownloads:Set<String>"),
                      "the queued ids are published for the rows")
        let declaration = try XCTUnwrap(Scan.blockBody(openedByLineContaining: "private var downloadQueue:", in: source),
                                        "downloadQueue declaration not found: re-point this guard")
        XCTAssertTrue(Scan.squeezedCode(of: Self.code(of: declaration)).contains("queuedDownloads="),
                      "every change of downloadQueue updates queuedDownloads")
        XCTAssertTrue(try body("isQueued").contains("queuedDownloads.contains(episodeId)"))

        // A tap and a queue push skip a queued id, as they skip an active download, and say so (episode id only).
        let request = try body("requestEpisode")
        XCTAssertTrue(Scan.squeezedCode(of: request).contains("!downloadManager.isQueued(episodeId:episodeId)"),
                      "a tap on a download that is waiting its turn must not ask the iPhone again")
        let auto = try body("processAutoDownloads")
        XCTAssertTrue(auto.contains("queued: downloadManager.isQueued(episodeId: id)"),
                      "a queued episode is not asked for on every queue push")
        for (name, text) in [("requestEpisode", request), ("processAutoDownloads", auto)] {
            let logged = text.components(separatedBy: "\n").filter { $0.contains("logger.debug") && $0.contains("its turn") }
            XCTAssertFalse(logged.isEmpty, "\(name) logs when it skips a queued download")
            for line in logged {
                for banned in ["\\(url", "streamUrl", "feedUrl", "\\(episode)", "\\(episode.title"] {
                    XCTAssertFalse(line.contains(banned), "\(name): the skip log names \(banned), not just the episode id")
                }
            }
        }
    }

    func test_rowBuilders_stampFeedUrl() throws {
        let source = try source()
        for name in ["handleEpisodesForFeed", "handleRecentEpisodes", "applyFeedCheck"] {
            let body = try XCTUnwrap(Scan.functionBody(named: name, in: source), "\(name) not found: re-point this guard")
            let rows = Self.callArguments(of: "WatchEpisode", in: Self.code(of: body))
            XCTAssertFalse(rows.isEmpty, "\(name) builds no WatchEpisode rows: re-point this guard")
            for row in rows {
                XCTAssertTrue(row.contains("feedUrl:"), "\(name) builds a row without its feed URL, so its login can't be found")
            }
        }
        let feedCheck = Self.code(of: try XCTUnwrap(Scan.functionBody(named: "applyFeedCheck", in: source)))
        XCTAssertTrue(feedCheck.contains("WatchWireFormat.playableURL(item.audioUrl, privacyMode:"),
                      "a feed check reads the feed itself, so the Watch applies the show's P3 setting to its enclosures")
    }
}
