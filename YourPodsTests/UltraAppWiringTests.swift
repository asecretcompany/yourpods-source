import XCTest

/// `YourPodsApp` wires YourPods Ultra's store, scheduler and the signals that drive them.
/// The App struct cannot be built in a test, and a deleted wiring line is the failure nothing else reports: the store would
/// simply never enable. So this reads the source, as `LifecycleSavesWiringTests` does.
final class UltraAppWiringTests: XCTestCase {

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func appSource() throws -> String { try source("YourPods/YourPods/YourPodsApp.swift") }
    private func playerManagerSource() throws -> String { try source("YourPods/YourPods/State/PlayerManager.swift") }
    private func audioManagerSource() throws -> String { try source("YourPods/YourPods/Audio/AudioManager.swift") }

    /// The text between the braces of the declaration or closure that starts with `signature`, found by counting braces
    /// (these bodies hold no braces in strings), with whole-line comments dropped so a comment never hides the statement
    /// a row names.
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
                    let inner = String(text[text.index(after: open)..<index])
                    return inner.split(separator: "\n", omittingEmptySubsequences: false)
                        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                        .joined(separator: "\n")
                }
            }
            index = text.index(after: index)
        }
        XCTFail("`\(signature)` is not closed")
        return ""
    }

    /// Whitespace runs collapsed to one space, so a row survives a reflow of the statement it names.
    private func flattened(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func region(from start: String, to end: String) throws -> String {
        let source = try appSource()
        let lower = try XCTUnwrap(source.range(of: start), "no `\(start)` in YourPodsApp.swift")
        let rest = source[lower.lowerBound...]
        let upper = try XCTUnwrap(rest.range(of: end), "no `\(end)` after `\(start)`")
        return String(rest[..<upper.lowerBound])
    }

    private func initRegion() throws -> String { try region(from: "    init() {", to: "    var body: some Scene {") }
    private func bodyRegion() throws -> String { try region(from: "    var body: some Scene {", to: "    // MARK: - Deferred Startup Save") }
    private func scenePhaseRegion() throws -> String { try region(from: ".onChange(of: scenePhase", to: "    // MARK: - Deferred Startup Save") }

    // MARK: - The scanner finds what it is meant to check

    func test_regions_areTheOnesTheRowsAreScopedTo() throws {
        let initText = try initRegion()
        XCTAssertTrue(flattened(initText).contains("let audio = AudioManager(queueDefaults: audioDefaults, queueSnapshotStore: queueStore, queuePersistenceReadOnly: launchPersistence.queuePersistenceReadOnly)"), "the init() region lost its isolated audio composition")
        XCTAssertTrue(initText.contains("bgRefresh.playerManager = player"), "the init() region stops short of the background-refresh wiring")
        XCTAssertTrue(try bodyRegion().contains(".environment(subscriptionManager)"), "the body region lost the environment chain")
        XCTAssertTrue(try scenePhaseRegion().contains("⟦scene-phase⟧"), "the scene-phase region lost its handler")
        XCTAssertTrue(try scenePhaseRegion().contains("podcastManager.cancelActiveSync()"), "the scene-phase region stops short of the background branch")
    }

    // MARK: - init()

    func test_init_buildsTheStoreOverTheScheduler_andWiresTheirInputs() throws {
        let flat = flattened(try initRegion())
        let rows = [
            "let ultraScheduler = UltraRefreshScheduler()",
            "let ultra = UltraStore(",
            "api: { ultraAccounts.ultraAPI() }",
            "guard subscription.modelContext != nil, !subscription.isDeleted else { return nil }",
            "return UltraLibraryEntry(url: subscription.url, title: subscription.title)",
            "isConnected: { network.isConnected }",
            "podcastSettings: { [weak podcast] feedUrl in",
            "settingsManager: settings, subscriptionManager: subscriptions, scheduler: ultraScheduler, defaults: launchDefaults, "
                + "recordsTierVerdict: { ultraAccounts.ultraOnlyAccount == nil })",
            "ultraScheduler.store = ultra",
            "ultraScheduler.refresh = { [weak ultra] in await ultra?.refresh() }",
            // A session answer that changes the account or its flag also re-reads the saved lists holding clips, and
            // each input also asks the showcase list. It tells the Ultra mode coordinator too, whose Settings
            // offer reads this answer, which is not observed.
            "subscriptions.onUltraAdvisoryChanged = { [weak ultra, weak player] isUltra, account in ultra?.advisoryDidChange(isUltra: isUltra, account: account) player?.ultraMode?.noteChanged() player?.savedListEngine?.ultraAdvisoryChanged(isUltra: isUltra, account: account); Task { @MainActor in await ultra?.refreshShowcase() } }",
            // Every activation first clears a stored Ultra-only mode that names the now-active profile.
            "player.onSyncClientChanged = { [weak ultra] in "
                + "Self.clearStoredModeNamingTheActiveProfile(activeProfileID: settings.activeProfileId, accounts: ultraAccounts) "
                + "ultra?.accountDidChange(to: ultraAccounts.accountKey); Task { @MainActor in await ultra?.refreshShowcase() } }",
            "podcast.onSyncCompleted = { [weak ultra] in ultra?.scheduler.kick() }",
            "_ultraStore = State(initialValue: ultra)",
        ]
        for row in rows {
            XCTAssertTrue(flat.contains(row), "YourPodsApp.init() no longer contains: \(row)")
        }
    }

    /// The Ultra account: one resolver, built before the launch rewire so the gate already knows the
    /// Ultra-only account when the saved gPodder profile is attached (`UltraOnlyStoreWiringTests` pins the order), and the hooks
    /// that tie it to the gate, the session and the store. A mode set or cleared re-applies the gate (`ultraOnlyModeDidChange`).
    func test_init_buildsTheUltraAccountResolver_andWiresItsHooks() throws {
        let flat = flattened(try initRegion())
        let rows = [
            "let savedProfileList = SavedProfileListCache(defaults: launchDefaults)",
            "let ultraAccounts = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(",
            "activeProfile: { [settings] in settings.activeProfileId.flatMap { id in savedProfileList.profiles.first { $0.id == id } } }",
            "savedProfiles: { savedProfileList.profiles }",
            "ultraOnlyProfileID: { [settings] in settings.ultraOnlyProfileID }",
            "setUltraOnlyProfileID: { [settings] in settings.ultraOnlyProfileID = $0 }",
            "wiredClient: { [weak podcast] in podcast?.currentSyncClient }",
            "signedInEmail: { FirebaseAuthProvider().currentUserEmail }",
            "isAccountLocked: { [weak entitlements] in entitlements?.isAccountLocked($0) ?? false }",
            "makeClient: { SyncClientFactory.makeClient(for: $0) as? YourPodsProClient }))",
            "entitlements.ultraOnlyAccount = { ultraAccounts.ultraOnlyAccount?.email }",
            "subscriptions.isUltraOnlyAccount = { email in "
                + "ultraAccounts.ultraOnlyAccount.map { EntitlementStore.isSameAccount(email, as: $0.email) } ?? false }",
            "ultraAccounts.onAccountLocked = { [weak entitlements] in entitlements?.recordAccountLocked(account: $0) }",
            "subscriptions.onSignedOut = { ultraAccounts.noteAccountStateChanged() }",
            "subscriptions.onSignedIn = { ultraAccounts.noteAccountStateChanged() }",
            "_ultraAccounts = State(initialValue: ultraAccounts)",
            "entitlements.onSyncAccessChanged = { [weak podcast, weak player, weak download, weak entitlements, weak subscriptions] in "
                + "ultraAccounts.noteAccountStateChanged() guard let podcast else { return }",
            "ultraAccounts.onChange = { [weak ultra, weak entitlements, weak ultraAccounts, weak player] change in "
                + "if change == .mode { entitlements?.ultraOnlyModeDidChange() } "
                + "let key = ultraAccounts?.accountKey "
                + "if ultra?.account == key { ultra?.reevaluate() } else { ultra?.accountDidChange(to: key) } "
                + "player?.ultraMode?.noteChanged() "
                + "Task { @MainActor in await ultra?.refreshShowcase() } }",
        ]
        for row in rows {
            XCTAssertEqual(flat.components(separatedBy: row).count - 1, 1, "YourPodsApp.init() must contain exactly once: \(row)")
        }
        XCTAssertEqual(flat.components(separatedBy: "UltraAccountResolver(").count - 1, 1, "exactly one resolver is built")
        XCTAssertEqual(flat.components(separatedBy: "ultraAccounts.onChange =").count - 1, 1)
        // Before the launch rewire, the session's isolation and the lock report are in place with the gate's.
        let rewireAt = try XCTUnwrap(flat.range(of: "podcast.setSyncClient(client, deviceId: active.deviceId)")).lowerBound
        for row in ["subscriptions.isUltraOnlyAccount =", "ultraAccounts.onAccountLocked ="] {
            XCTAssertLessThan(try XCTUnwrap(flat.range(of: row)).lowerBound, rewireAt, "`\(row)` is wired before the launch rewire")
        }
        // The store's hook is wired after the store exists and before the launch seed.
        let storeAt = try XCTUnwrap(flat.range(of: "let ultra = UltraStore(")).lowerBound
        let changeAt = try XCTUnwrap(flat.range(of: "ultraAccounts.onChange =")).lowerBound
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)")).lowerBound
        XCTAssertLessThan(storeAt, changeAt)
        XCTAssertLessThan(changeAt, seedAt)
        // Nothing Ultra reads the wired sync client as a Pro client any more: the resolver hands out the client.
        XCTAssertFalse(flat.contains("currentSyncClient as? YourPodsProClient) }"), "an Ultra call still reads the wired client")
        XCTAssertFalse(flat.contains("ultra?.accountDidChange(to: settings"), "the store's account still follows the active profile")
    }

    /// A stored Ultra-only mode never names the active profile. Every activation clears one
    /// that does, as the first line of `player.onSyncClientChanged` (the row above). The launch client is attached before that hook
    /// exists, so the app runs the same check once itself: inside `if attachesSyncProfile` (a Mac test host writes nothing), after
    /// `ultraAccounts.onChange` (so the gate and the store hear it) and before the store's launch seed. The check is the policy's.
    func test_init_clearsAStoredModeNamingTheActiveProfile_atEveryActivation_andOnceAtLaunch() throws {
        let flat = flattened(try initRegion())
        let call = "Self.clearStoredModeNamingTheActiveProfile(activeProfileID: settings.activeProfileId, accounts: ultraAccounts)"
        XCTAssertEqual(flat.components(separatedBy: call).count - 1, 2, "once in the hook, once at launch")
        let launch = "if attachesSyncProfile { \(call) }"
        XCTAssertEqual(flat.components(separatedBy: launch).count - 1, 1, "the launch check, behind attachesSyncProfile")
        let launchAt = try XCTUnwrap(flat.range(of: launch)).lowerBound
        let changeAt = try XCTUnwrap(flat.range(of: "ultraAccounts.onChange =")).lowerBound
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)")).lowerBound
        let rewireAt = try XCTUnwrap(flat.range(of: "podcast.setSyncClient(client, deviceId: active.deviceId)")).lowerBound
        XCTAssertLessThan(rewireAt, launchAt, "after the launch client is attached")
        XCTAssertLessThan(changeAt, launchAt, "after the resolver's change hook is wired")
        XCTAssertLessThan(launchAt, seedAt, "before the store's launch seed")

        let helper = flattened(try body(of: "static func clearStoredModeNamingTheActiveProfile(", in: try appSource()))
        XCTAssertTrue(helper.contains("guard UltraChoicePolicy.shouldClearStoredMode(activeProfileID: activeProfileID, "
                                      + "storedModeProfileID: accounts.storedModeProfileID) else { return }"), "the policy decides")
        XCTAssertTrue(helper.contains("accounts.clearUltraOnly()"))
    }

    /// The Ultra mode coordinator: built once, only in a process that attaches a sync profile (never in a Mac test host,
    /// the developer's real app), after the device state, over the resolver, the gate and the managers, and held by the player
    /// manager. Its sync is one `refreshAndSync` with the listener's strategy, as `SyncSetupView` builds `runFirstSync`, and its
    /// Ultra flag is the store's account-keyed advisory. The resolver's change hook tells it, so a view reading it redraws.
    func test_init_buildsTheUltraModeCoordinator_besideTheDeviceState() throws {
        let flat = flattened(try initRegion())
        let rows = [
            "if attachesSyncProfile { player.ultraMode = UltraModeCoordinator(dependencies: UltraModeCoordinator.Dependencies(",
            "accounts: ultraAccounts, settings: settings, podcasts: podcast, entitlements: entitlements, subscriptions: subscriptions,",
            "defaults: launchDefaults, ultraAdvisory: { [weak ultra] in ultra?.advisory ?? (false, nil) },",
            "runSync: { [weak podcast, weak player, weak download] in guard let podcast, let player, let download else { return } "
                + "let strategy = settings.syncConflictStrategy "
                + "let conflicts = await podcast.refreshAndSync(playerManager: player, downloadManager: download, "
                + "settingsManager: settings, strategy: strategy) "
                + "player.deliverConflicts(conflicts, strategy: strategy) }))",
        ]
        for row in rows {
            XCTAssertEqual(flat.components(separatedBy: row).count - 1, 1, "YourPodsApp.init() must contain exactly once: \(row)")
        }
        XCTAssertEqual(flat.components(separatedBy: "UltraModeCoordinator(").count - 1, 1, "exactly one coordinator is built")
        let stateAt = try XCTUnwrap(flat.range(of: "player.ultraDeviceState = UltraDeviceState(")).lowerBound
        let modeAt = try XCTUnwrap(flat.range(of: "player.ultraMode = UltraModeCoordinator(")).lowerBound
        let changeAt = try XCTUnwrap(flat.range(of: "ultraAccounts.onChange =")).lowerBound
        XCTAssertLessThan(stateAt, modeAt, "built after the device state")
        XCTAssertLessThan(modeAt, changeAt, "built before the change hook that tells it")
        XCTAssertTrue(flattened(try playerManagerSource()).contains("@ObservationIgnored var ultraMode: UltraModeCoordinator?"),
                      "the player manager holds it, beside the device state")
    }

    /// The done-mark outbox reads the store's account and flag at every use and is handed to the player manager,
    /// which the Pro orchestrator replays it through. Without the hand-off a failed post would never be retried.
    func test_init_buildsTheDoneMarkOutbox_overTheStoresAccountAndFlag_andHandsItToThePlayerManager() throws {
        let flat = flattened(try initRegion())
        let row = "player.ultraPlayedOutbox = UltraPlayedOutbox( defaults: launchDefaults, "
            + "account: { [weak ultra] in ultra?.account }, isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })"
        XCTAssertTrue(flat.contains(row), "YourPodsApp.init() no longer builds the outbox over the store's account and flag")
        XCTAssertEqual(flat.components(separatedBy: "UltraPlayedOutbox(").count - 1, 1, "exactly one outbox is built")
    }

    /// The listener's votes: the book is keyed by the store's account, the outbox sends only while the
    /// store is enabled, a tap drains through the YourPods client, a 409 re-reads the episode and a 403 `ratings_closed` hides the
    /// thumbs. The book holds no store and the store holds the book, so every closure names the root objects weakly. Without the
    /// hand-off to the player manager the Pro orchestrator has nothing to drain, and without the store's book no read is merged.
    func test_init_buildsTheVoteBookAndItsOutbox_overTheStoresAccountAndFlag_andWiresTheirHooks() throws {
        let flat = flattened(try initRegion())
        let rows = [
            "let ultraVotes = UltraVoteBook(defaults: launchDefaults, account: { [weak ultra] in ultra?.account })",
            "ultra.voteBook = ultraVotes",
            "let ultraVoteOutbox = UltraVoteOutbox(book: ultraVotes, isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })",
            "ultraVoteOutbox.onStale = { [weak ultra] target in Task { @MainActor in await ultra?.rereadEpisode(for: target) } }",
            "ultraVoteOutbox.onClosed = { [weak ultra] in ultra?.ratingsDidClose() }",
            "player.ultraVoteOutbox = ultraVoteOutbox",
            "ultraVotes.onWrite = { [weak player, weak ultra] in",
            "await player?.ultraVoteOutbox?.drain(using: ultraAccounts.voteAPI(), boundTo: account)",
        ]
        for row in rows {
            XCTAssertTrue(flat.contains(row), "YourPodsApp.init() no longer contains: \(row)")
        }
        XCTAssertEqual(flat.components(separatedBy: "UltraVoteBook(").count - 1, 1, "exactly one vote book is built")
        XCTAssertEqual(flat.components(separatedBy: "UltraVoteOutbox(").count - 1, 1, "exactly one vote outbox is built")
        // After the done-mark outbox, and before the launch seed that can enable the store: a hook set later could miss the first tap.
        let doneMarksAt = try XCTUnwrap(flat.range(of: "player.ultraPlayedOutbox = UltraPlayedOutbox("), "the done-mark outbox moved")
        let bookAt = try XCTUnwrap(flat.range(of: "let ultraVotes = UltraVoteBook("), "the book is not built")
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)"), "the launch seed moved")
        XCTAssertLessThan(doneMarksAt.lowerBound, bookAt.lowerBound, "the book is built after the done-mark outbox")
        XCTAssertLessThan(bookAt.lowerBound, seedAt.lowerBound, "and before the launch seed can enable the store")
    }

    /// The launch sync client is attached before the hook exists, so the launch account must be seeded.
    func test_init_seedsTheLaunchAccount_afterTheClientIsAttachedAndEveryHookIsWired() throws {
        let flat = flattened(try initRegion())
        let seed = "ultra.accountDidChange(to: ultraAccounts.accountKey)"
        XCTAssertEqual(flat.components(separatedBy: seed).count - 1, 1, "the launch-account seed must appear exactly once")
        let seedAt = try XCTUnwrap(flat.range(of: seed)).lowerBound
        let attachedAt = try XCTUnwrap(flat.range(of: "podcast.setSyncClient(client, deviceId: active.deviceId)")).lowerBound
        let lastHookAt = try XCTUnwrap(flat.range(of: "podcast.onSyncCompleted =")).lowerBound
        XCTAssertLessThan(attachedAt, seedAt, "the seed must come after the launch sync client is attached")
        XCTAssertLessThan(lastHookAt, seedAt, "the seed must come after the hooks are wired")
    }

    /// The transcript reader reaches Ultra only through the lookup the store builds. Both platforms build one
    /// composition before the store, so it is handed its lookup after the store exists and before the launch seed.
    func test_init_pointsTheTranscriptReaderAtTheStore_afterItIsBuilt_andBeforeTheLaunchSeed() throws {
        let flat = flattened(try initRegion())
        let storeAt = try XCTUnwrap(flat.range(of: "let ultra = UltraStore("))
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)"))
        let statement = "transcriptComposition.ultraLookup = ultra.transcriptLookup()"
        XCTAssertEqual(flat.components(separatedBy: statement).count - 1, 1, "`\(statement)` must appear exactly once")
        let at = try XCTUnwrap(flat.range(of: statement), "YourPodsApp.init() no longer contains: \(statement)")
        XCTAssertLessThan(storeAt.lowerBound, at.lowerBound, "the store must exist first")
        XCTAssertLessThan(at.lowerBound, seedAt.lowerBound, "and the lookup is set before the launch seed can enable the store")
        // The statement assigns on the very object the scenes are given.
        XCTAssertTrue(flat.contains("_transcriptPresentation = State(initialValue: transcriptComposition)"),
                      "the composition the lookup is assigned on is what the scenes receive")
        XCTAssertFalse(flat.contains("TranscriptPresentationContext(resolver:"), "the app no longer builds the iOS-only context")
    }

    /// The chapters reach Ultra through the provider the coordinator is handed (`setUltraProvider`), and the playing item's chapters
    /// re-resolve when Ultra's files change. Both come after the store exists and before the launch seed can enable it, so the hook
    /// is in place for the first change a launch enable causes. The hook names the coordinator and the audio manager weakly.
    func test_init_pointsTheChapterCoordinatorAtTheStore_andHooksTheFilesChange_afterItIsBuilt_andBeforeTheLaunchSeed() throws {
        let flat = flattened(try initRegion())
        let storeAt = try XCTUnwrap(flat.range(of: "let ultra = UltraStore("))
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)"))
        let statements = [
            ("provider", "chapterCoord.setUltraProvider(ultra)"),
            ("files hook", "ultra.onFilesChanged = { [weak chapterCoord, weak audio] in "
                + "Task { @MainActor in await chapterCoord?.ultraFilesChanged(currentItem: audio?.currentItem) } }"),
        ]
        for (name, statement) in statements {
            XCTAssertEqual(flat.components(separatedBy: statement).count - 1, 1, "\(name): `\(statement)` must appear exactly once")
            let at = try XCTUnwrap(flat.range(of: statement), "\(name): YourPodsApp.init() no longer contains: \(statement)")
            XCTAssertLessThan(storeAt.lowerBound, at.lowerBound, "\(name): the store must exist first")
            XCTAssertLessThan(at.lowerBound, seedAt.lowerBound, "\(name): and it is wired before the launch seed can enable the store")
        }
        let coordinatorAt = try XCTUnwrap(flat.range(of: "let chapterCoord = ChapterCoordinator()"))
        XCTAssertLessThan(coordinatorAt.lowerBound, storeAt.lowerBound, "the coordinator is built before the store it is pointed at")
    }

    func test_init_handsTheSchedulerToBackgroundRefresh_besideTheManagers() throws {
        let flat = flattened(try initRegion())
        let player = try XCTUnwrap(flat.range(of: "bgRefresh.playerManager = player"))
        let scheduler = try XCTUnwrap(flat.range(of: "bgRefresh.ultraScheduler = ultraScheduler"),
                                      "the Mac's app delegate reaches the scheduler through BackgroundRefreshService")
        XCTAssertLessThan(player.lowerBound, scheduler.lowerBound, "wired beside playerManager, after it")
        XCTAssertEqual(flat.components(separatedBy: "bgRefresh.ultraScheduler =").count - 1, 1)
    }

    // MARK: - The environment key

    func test_body_seedsTheOptionalStoreKeyInBothScenes_andNeverAsARequiredObject() throws {
        let flat = flattened(try bodyRegion())
        let appearance = try XCTUnwrap(flat.range(of: ".environment(\\.glassAppearance, settingsManager.glassAppearance)"))
        let key = try XCTUnwrap(flat.range(of: ".environment(\\.ultraStore, ultraStore)"),
                                "the root no longer seeds the optional `\\.ultraStore` key")
        let container = try XCTUnwrap(flat.range(of: ".modelContainer(modelContainer)"))
        XCTAssertLessThan(appearance.lowerBound, key.lowerBound, "seeded beside the optional appearance key")
        XCTAssertLessThan(key.lowerBound, container.lowerBound)
        // The two scenes' chains, plus one seed AFTER each Mac scene's `.macUnlockSheet(…)` so the unlock sheet's Data & Privacy screen
        // carries the key (the main window's Mac block, the Transcript Search window, the Live Captions window; Settings' chain is
        // already outside its sheet): `UltraSheetInjectionTests.appRootUnlockProblems` pins where. One more, after the main window's
        // `.modifier(MacWindowHost(…))`: the host reads the key where it is applied and seeds it on the export sheet's window.
        XCTAssertEqual(flat.components(separatedBy: ".environment(\\.ultraStore,").count - 1, 6)
        XCTAssertFalse(flat.contains(".environment(ultraStore)"),
                       "a required environment object traps in a sheet window on the Mac: seed the optional `\\.ultraStore` key only")
    }

    // MARK: - The run player

    /// The run player is built over the player manager as its segment engine and the audio manager as its
    /// cue, and handed to the player manager, which routes segment events, Play and seeks through it. The done mark on the
    /// finished run is the store's local mark and then the outbox, posted through the Ultra account's client (`ultraAccounts.ultraAPI()`).
    func test_init_buildsTheRunPlayer_overTheEngine_andHandsItToThePlayerManager() throws {
        let flat = flattened(try initRegion())
        let rows = [
            "let ultraPlayer = UltraRunPlayer( engine: player, cue: audio, "
                + "announcer: UltraJumpAnnouncer(isActive: { [weak ultraScheduler] in ultraScheduler?.isForeground ?? false }), "
                + "settings: { UltraRunSettings(jumpNote: settings.ultraTopicJumpNote, jumpSound: settings.ultraTopicJumpSound, "
                + "nextLeavesTopic: settings.ultraTopicNextLeavesTopic) }, "
                + "resumeListener: { [weak player] in player?.play() }, "
                + "currentItemId: { [weak audio] in audio?.currentItem?.id }, "
                + "localFile: { [weak download] in download?.localUrl(for: $0) }, "
                + "account: { [weak ultra] in ultra?.account }, "
                + "onFinished: { [weak ultra, weak player] finished, account in "
                + "ultra?.clipFinished(finished.clipId, account: account, outbox: player?.ultraPlayedOutbox, "
                + "using: ultraAccounts.ultraAPI()) }, "
                + "protectLoad: { [weak audio] in audio?.advanceProtection(name: $0) }, "
                + "shouldResumeAfterNaturalEnd: { [weak player, weak sleepTimer] in "
                + "guard sleepTimer?.isAutomaticallyArmed == true else { return true } "
                + "return !(player?.consumeAutoAdvanceVeto() ?? false) })",
            "player.ultraRun = ultraPlayer",
            "_ultraRun = State(initialValue: ultraPlayer)",
        ]
        for row in rows {
            XCTAssertTrue(flat.contains(row), "YourPodsApp.init() no longer contains: \(row)")
        }
        XCTAssertEqual(flat.components(separatedBy: "UltraRunPlayer(").count - 1, 1, "exactly one run player is built")
        let outbox = try XCTUnwrap(flat.range(of: "player.ultraPlayedOutbox = UltraPlayedOutbox("))
        let run = try XCTUnwrap(flat.range(of: "let ultraPlayer = UltraRunPlayer("))
        XCTAssertLessThan(outbox.lowerBound, run.lowerBound, "the outbox the run's done mark records into is built first")
    }

    /// The finished-clip hook records no done mark of its own: it goes through the store's `clipFinished`, which records only while Ultra
    /// is on. An account without Ultra reads a showcase podcast's results read-only, so a clip it plays to its end
    /// makes no `clips/played` mark; the outbox's queue would otherwise hold one that is sent when the account gets Ultra.
    func test_init_theFinishedClipHook_recordsOnlyThroughTheStoresGate() throws {
        let flat = flattened(try initRegion())
        let start = try XCTUnwrap(flat.range(of: "onFinished: {"))
        let end = try XCTUnwrap(flat[start.upperBound...].range(of: "protectLoad:"))
        let hook = String(flat[start.upperBound..<end.lowerBound])
        XCTAssertFalse(Self.recordsByItself(hook), "the finish hook must not call the outbox itself: `ultra?.clipFinished` checks the flag first")
        XCTAssertTrue(hook.contains("ultra?.clipFinished(finished.clipId, account: account, outbox: player?.ultraPlayedOutbox,"), hook)
        // Planted negatives: the unguarded form the hook had before, and one that records beside the store's call.
        XCTAssertTrue(Self.recordsByItself("[weak ultra, weak player] finished, account in ultra?.markPlayedLocally(clipId: finished.clipId) "
            + "player?.ultraPlayedOutbox?.recordAndSend(clipId: finished.clipId, account: account, using: client) }, "),
                      "planted: the old unguarded hook is flagged")
        XCTAssertTrue(Self.recordsByItself(hook + " player?.ultraPlayedOutbox?.recordAndSend(clipId: x, account: account, using: client)"),
                      "planted: a second, unguarded record beside the store's call is flagged")
    }

    private static func recordsByItself(_ hook: String) -> Bool { hook.contains("recordAndSend(") }

    /// Nothing may hold the player manager strongly from inside the run (the manager owns the run), and the run's own
    /// closures name the root objects weakly.
    func test_init_theRunPlayersClosures_neverHoldThePlayerManagerStrongly() throws {
        let flat = flattened(try initRegion())
        let start = try XCTUnwrap(flat.range(of: "let ultraPlayer = UltraRunPlayer("))
        let end = try XCTUnwrap(flat[start.upperBound...].range(of: "player.ultraRun = ultraPlayer"))
        let text = String(flat[start.upperBound..<end.lowerBound])
        for strong in ["resumeListener: { player", "onFinished: { ultra", "onFinished: { player", "onFinished: { podcast"] {
            XCTAssertFalse(text.contains(strong), "`\(strong)` captures a root object strongly")
        }
    }

    /// Up Next's clip rows reach the Ultra store only through these two closures. Each is wired once, after the
    /// run player and before the store's run-end hook, and the done-mark closure holds none of the root objects strongly (the player
    /// manager owns it). It records into the store and the outbox as the run player's finished-clip hook does, but with no flag check of
    /// its own: a clip row is queued only while Ultra is on (`canQueueClips`), and one restored at launch before the session answers is an
    /// Ultra account's own, whose mark is recorded and waits for the flag. The same goes for an account that had Ultra and lost it: it keeps the clip
    /// rows it restores, and Mark Done on one files a done mark that waits in the outbox, unsent, because the drain is gated on the flag.
    func test_init_wiresTheQueueClipClosures_onceEach_andWeakly() throws {
        let flat = flattened(try initRegion())
        let enabled = "player.ultraIsEnabled = { [weak ultra] in ultra?.isEnabled ?? false }"
        XCTAssertEqual(flat.components(separatedBy: "player.ultraIsEnabled =").count - 1, 1, "ultraIsEnabled is assigned exactly once")
        XCTAssertEqual(flat.components(separatedBy: enabled).count - 1, 1, "ultraIsEnabled reads the store weakly")
        XCTAssertEqual(flat.components(separatedBy: "player.markClipDone =").count - 1, 1, "markClipDone is assigned exactly once")
        let header = "player.markClipDone = { [weak ultra, weak player] clipId in"
        XCTAssertEqual(flat.components(separatedBy: header).count - 1, 1, "markClipDone captures ultra and player weakly")
        let start = try XCTUnwrap(flat.range(of: header))
        let end = try XCTUnwrap(flat[start.upperBound...].range(of: "ultra.onRunMustEnd ="))
        let body = String(flat[start.upperBound..<end.lowerBound])
        for call in ["guard let account = ultra?.account else {",
                     "ultra?.markPlayedLocally(clipId: clipId)",
                     "player?.ultraPlayedOutbox?.recordAndSend(clipId: clipId, account: account, "
                        + "using: ultraAccounts.ultraAPI())"] {
            XCTAssertTrue(body.contains(call), "the markClipDone closure no longer contains: \(call)")
        }
        let playerAt = try XCTUnwrap(flat.range(of: "player.ultraRun = ultraPlayer"))
        let enabledAt = try XCTUnwrap(flat.range(of: enabled))
        XCTAssertLessThan(playerAt.lowerBound, enabledAt.lowerBound, "wired after the run player exists")
        XCTAssertLessThan(enabledAt.lowerBound, start.lowerBound)
    }

    /// Clip rows in Up Next reach the driver only through the engine's router. Without these lines a clip
    /// row at the head blocks Next and the end of the episode, since the engine skips a row it has no router for. The player manager
    /// owns the driver (the run player holds it through a weak closure), the router holds it weakly, and the measured-length lookup
    /// reads the store weakly. All of it is built once, after the run player exists.
    func test_init_installsTheUpNextDriver_ownedByThePlayer_routerAndLookupWeak() throws {
        let flat = flattened(try initRegion())
        let rows = [
            "let upNextDriver = UltraUpNextDriver(host: player, runner: ultraPlayer)",
            "player.upNextDriver = upNextDriver",
            "audio.clipRowRouter = { [weak upNextDriver] row, entry in upNextDriver?.enter(row, entry) }",
            "player.measuredDurationLookup = { [weak ultra] row in",
            "return ultra?.episode(for: subject)?.measuredDurationSec",
        ]
        for row in rows {
            XCTAssertEqual(flat.components(separatedBy: row).count - 1, 1, "YourPodsApp.init() must contain exactly once: \(row)")
        }
        XCTAssertEqual(flat.components(separatedBy: "UltraUpNextDriver(").count - 1, 1, "exactly one driver is built")
        XCTAssertEqual(flat.components(separatedBy: "audio.clipRowRouter =").count - 1, 1, "exactly one router is installed")
        let playerAt = try XCTUnwrap(flat.range(of: "player.ultraRun = ultraPlayer"))
        let driverAt = try XCTUnwrap(flat.range(of: "let upNextDriver = UltraUpNextDriver("))
        let routerAt = try XCTUnwrap(flat.range(of: "audio.clipRowRouter ="))
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)"))
        XCTAssertLessThan(playerAt.lowerBound, driverAt.lowerBound, "the driver runs over the run player, built after it")
        XCTAssertLessThan(driverAt.lowerBound, routerAt.lowerBound)
        XCTAssertLessThan(routerAt.lowerBound, seedAt.lowerBound, "installed before the launch seed can enable the store")
    }

    // MARK: - The run ends with the flag and the account

    /// Nothing else stops a run when the account switches, signs out or Ultra lapses: the banner and the audio would outlive the
    /// flag (a dark-gate violation) and a done mark could land on the wrong account. The store tells the run player to stop.
    func test_init_pointsTheStoresRunEndAtTheRunPlayersStop() throws {
        let flat = flattened(try initRegion())
        // The run stops, and the clip rows in Up Next go with it (locally only).
        let hook = "ultra.onRunMustEnd = { [weak ultraPlayer, weak player] in ultraPlayer?.stop() player?.dropClipRowsLocally() }"
        XCTAssertEqual(flat.components(separatedBy: hook).count - 1, 1, "YourPodsApp.init() no longer ends the run when the store says so")
        let hookAt = try XCTUnwrap(flat.range(of: hook))
        let playerAt = try XCTUnwrap(flat.range(of: "player.ultraRun = ultraPlayer"))
        let seedAt = try XCTUnwrap(flat.range(of: "ultra.accountDidChange(to: ultraAccounts.accountKey)"))
        XCTAssertLessThan(playerAt.lowerBound, hookAt.lowerBound, "wired after the run player exists")
        XCTAssertLessThan(hookAt.lowerBound, seedAt.lowerBound, "and before the launch seed can report an account")
    }

    /// The store's hook fires where enablement SETTLES off or the account changes: `reevaluate()` finding no entry point, a 402 that
    /// revokes the advisory, and `accountDidChange(to:)`. It must not fire from `disable()`: `accountDidChange(to:)` calls
    /// `disable()` then `reevaluate()` on every `setSyncClient` and the store ends enabled again, so a hook there would end a
    /// topic on any client reinstall.
    func test_theStore_endsTheRun_whereEnablementSettlesOffOrTheAccountChanges_neverFromDisable() throws {
        let store = try source("YourPods/YourPods/State/Ultra/UltraStore.swift")
        let disable = flattened(try body(of: "    func disable() {", in: store))
        XCTAssertFalse(disable.contains("onRunMustEnd") || disable.contains("endRun("),
                       "disable() must not end the run: accountDidChange(to:) calls it on every client reinstall")
        XCTAssertEqual(flattened(try body(of: "    private func endRun() {", in: store)), "onRunMustEnd?()")

        let reevaluate = flattened(try body(of: "    func reevaluate() {", in: store))
        XCTAssertTrue(reevaluate.contains("let wasEnabled = isEnabled disable() if wasEnabled { endRun() } return"),
                      "reevaluate() ends the run when it turns an enabled store off: \(reevaluate)")
        let revoke = flattened(try body(of: "    private func revokeAdvisoryAndDisable() {", in: store))
        XCTAssertTrue(revoke.hasPrefix("let wasEnabled = isEnabled") && revoke.hasSuffix("disable() if wasEnabled { endRun() }"),
                      "an Ultra 402 ends the run: \(revoke)")
        let change = flattened(try body(of: "    func accountDidChange(to account: String?) {", in: store))
        XCTAssertTrue(change.contains("let previous = self.account let accountChanged = previous != normalized"), "the account change is read before it is applied: \(change)")
        XCTAssertTrue(change.contains("let wasEnabled = isEnabled"), "and so is the flag")
        XCTAssertTrue(change.hasSuffix("disable() reevaluate() if (accountChanged && previous != nil) || (wasEnabled && !isEnabled) { endRun() }"),
                      "a different account (not the first one a nil-account store learns, the launch seed), or a flag that did not survive the reinstall, ends the run; the same client again does not: \(change)")
    }

    /// The sync captures the active account at its start, with the client it holds, and the drain is bound to it.
    func test_proOrchestrator_capturesTheAccountAtTheStartOfTheSync_andBindsTheDoneMarkDrainToIt() throws {
        let text = try source("YourPods/YourPods/Services/Sync/ProSyncOrchestrator.swift")
        let sync = flattened(try body(of: "    func sync(", in: text))
        let capture = try XCTUnwrap(sync.range(of: "let ultraAccountAtStart = playerManager.ultraPlayedOutbox?.activeAccount"),
                                    "sync() must capture the active account before any step runs: \(sync.prefix(300))")
        let background = try XCTUnwrap(sync.range(of: "return await syncBackground("))
        XCTAssertLessThan(capture.lowerBound, background.lowerBound, "captured before either cycle starts")
        XCTAssertEqual(sync.components(separatedBy: "ultraAccountAtStart: ultraAccountAtStart").count - 1, 2,
                       "both cycles receive the account the sync started under")
        XCTAssertEqual(flattened(text).components(separatedBy: "drainUltraDoneMarks(playerManager: playerManager, accountAtStart: ultraAccountAtStart)").count - 1, 2,
                       "and both drain through it")
        let drain = flattened(try body(of: "    private func drainUltraDoneMarks(", in: text))
        XCTAssertTrue(drain.contains("await outbox.drain(using: client as? any UltraAPI, boundTo: accountAtStart)"),
                      "the drain is bound to the account the sync started under: \(drain)")
    }

    func test_body_seedsTheOptionalRunKey_beside_theStoreKey_inBothScenes() throws {
        let flat = flattened(try bodyRegion())
        let both = ".environment(\\.ultraStore, ultraStore) .environment(\\.ultraRun, ultraRun)"
        XCTAssertEqual(flat.components(separatedBy: both).count - 1, 2,
                       "every scene that seeds \\.ultraStore seeds \\.ultraRun right after it (the main window and the Mac's second window)")
        XCTAssertEqual(flat.components(separatedBy: ".environment(\\.ultraRun,").count - 1, 2)
        XCTAssertFalse(flat.contains(".environment(ultraRun)"),
                       "a required environment object traps in a sheet window on the Mac: seed the optional `\\.ultraRun` key only")
    }

    // MARK: - PlayerManager

    /// Segment events reach the run inline: an arbiter that hopped them to a later turn would make the jump's own pause
    /// look like the listener's (the run reads the echo while `pauseSegment()` is still on the stack), and a Pause during
    /// the jump followed by Play could resume from the old part's end.
    func test_playerManager_deliversSegmentEventsToTheRun_inline() throws {
        let text = try playerManagerSource()
        let closure = try body(of: "audioManager.onSegmentEvent = ", in: text)
        XCTAssertTrue(closure.contains("self?.ultraRun?.handle(event)"), "the onSegmentEvent closure no longer calls ultraRun?.handle")
        for hop in ["Task", "DispatchQueue", "await", "async", "performOnMainActor"] {
            XCTAssertFalse(closure.contains(hop), "the onSegmentEvent closure hops (`\(hop)`): the event must reach the run on the engine's own stack")
        }
        XCTAssertTrue(closure.contains("⟦segment⟧ event"), "the diagnostic log of the events was dropped")
    }

    /// A Play the run takes never reaches `AudioManager.play()`, which is where the Mac records a command
    /// (`MacAutomaticPauseWiringGuardTests`: canonical commands invalidate before any branch). So the early return records it
    /// itself, or a swallowed press would leave a pending automatic resume free to override the listener.
    func test_playerManager_play_asksTheRunFirst_andARunTakenPressStillRecordsTheMacCommand() throws {
        let play = try body(of: "    func play() {", in: try playerManagerSource())
        let flat = flattened(play)
        XCTAssertTrue(flat.hasPrefix("if ultraRun?.interceptPlay() == true { audioManager.recordMacPlaybackCommand() "
                                     + "pushWidgetUpdate() return } audioManager.play()"),
                      "PlayerManager.play() must ask the run before it touches the engine, and record the Mac command when the run takes the press: \(flat.prefix(200))")
    }

    func test_playerManager_togglePlayPause_readsWhatTheButtonDisplays() throws {
        let toggle = flattened(try body(of: "    func togglePlayPause() {", in: try playerManagerSource()))
        XCTAssertEqual(toggle, "if displaysPlaying { pause() } else { play() }")
        let text = try playerManagerSource()
        XCTAssertTrue(flattened(text).contains("var displaysPlaying: Bool { isPlaying || ultraRun?.isJumping == true }"))
    }

    /// The spinner rule, beside `displaysPlaying` and read by all play controls: buffering, except during the jump,
    /// whose own paused load sets the engine's flag while the button reads Pause.
    func test_playerManager_showsPlayLoading_isBufferingExceptDuringTheJump() throws {
        let flat = flattened(try playerManagerSource())
        XCTAssertTrue(flat.contains("var showsPlayLoading: Bool { UltraResultsLayout.showsLoading(isBuffering: isBuffering, isJumping: ultraRun?.isJumping == true) }"),
                      "PlayerManager.showsPlayLoading is the one place the rule lives")
        let displays = try XCTUnwrap(flat.range(of: "var displaysPlaying: Bool"))
        let loading = try XCTUnwrap(flat.range(of: "var showsPlayLoading: Bool"))
        XCTAssertLessThan(displays.lowerBound, loading.lowerBound)
        XCTAssertLessThan(flat.distance(from: displays.lowerBound, to: loading.lowerBound), 800, "next to displaysPlaying (its doc comment between)")
    }

    /// The Mac's Controls and Dock menus enable Next from `PlaybackMenuCommand.State`: with a topic playing and Up Next
    /// empty, Next is still the jump to the next part, so the state carries whether a run owns the player and Next reads it.
    func test_playbackMenuCommand_nextIsEnabledWhileARunOwnsThePlayer_andTheStateSaysSo() throws {
        let text = try source("YourPods/YourPods/Services/PlaybackMenuCommand.swift")
        let enabled = flattened(try body(of: "func isEnabled(in state: State) -> Bool {", in: text))
        XCTAssertTrue(enabled.contains("case .nextEpisode: return state.hasCurrentEpisode && (state.upNextCount > 0 || state.runOwnsPlayer)"),
                      "Next is enabled by Up Next or by a run that owns the player")
        let state = flattened(try body(of: "static func state(of player: PlayerManager) -> State {", in: text))
        XCTAssertTrue(state.contains("runOwnsPlayer: UltraResultsLayout.ownsPlayer(status: player.ultraRun?.status ?? .idle, "
                                     + "itemIsRunPart: player.audioManager.currentItem?.isUltraRunPart == true)"),
                      "the state asks the one ownership gate, which reads the item only for a live run: \(state)")
    }

    func test_playerManager_seeks_askTheRunOnce_andActOnlyOnWhatItAnswers() throws {
        let text = try playerManagerSource()
        let seek = flattened(try body(of: "    func seek(to seconds: TimeInterval) {", in: text))
        XCTAssertTrue(seek.hasPrefix("if performRunSeek(to: seconds) { return }"), "seek(to:) must route through the run first: \(seek.prefix(100))")
        let relative = flattened(try body(of: "    func seekRelative(seconds: TimeInterval) {", in: text))
        XCTAssertTrue(relative.hasPrefix("if performRunSkip(by: seconds) { return } "
                                         + "let target = AudioManager.clampedSeekTarget(position: currentPosition, delta: seconds, duration: currentDuration) "
                                         + "closeAndRecordSegment()"),
                      "seekRelative must offer the skip to the run first, then clamp and record for the engine: \(relative.prefix(200))")
        XCTAssertFalse(relative.contains("performRunSeek("),
                       "a run's skip is performRunSkip's: once it declines, no run owns the item, so seekDecision would answer nil too")
        let skipHelper = flattened(try body(of: "private func performRunSkip(by delta: TimeInterval) -> Bool {", in: text))
        XCTAssertEqual(skipHelper, "guard ultraRun?.skip(by: delta) == true else { return false } "
                       + "audioManager.recordMacPlaybackCommand() return true",
                       "a skip the run took is recorded as a Mac command (no engine call happens for a skip past the end), and the run call "
                       + "lives in the helper, never in seekRelative's own body")
        let helper = flattened(try body(of: "private func performRunSeek(to seconds: TimeInterval) -> Bool {", in: text))
        XCTAssertEqual(helper, "guard let decision = ultraRun?.seekDecision(forFileTarget: seconds) else { return false } "
                       + "switch decision { case .seek(let target): audioManager.seek(to: target) "
                       + "case .endOfPart: audioManager.recordMacPlaybackCommand() ultraRun?.handleEndOfPart() "
                       + "case .handled: audioManager.recordMacPlaybackCommand() } return true",
                       "the run's answer must be performed exactly (seekDecision records the seek it returns); a seek the engine never hears "
                       + "(the end of the part, or one the run performs as a load) records the Mac command itself, as every other seek does")
        XCTAssertEqual(text.components(separatedBy: "seekDecision(forFileTarget:").count - 1, 1, "one place asks the run where a seek lands")
    }

    /// The resume rule's read goes through the engine seam as the audio manager's INTENT (`wantsPlayback`), not its sound
    /// (`isPlaying`, false while a stream buffers or recovers): a topic started while the listener's episode buffers must
    /// hand it back playing.
    func test_playerManager_answersTheResumeRulesQuestionWithTheEnginesIntent() throws {
        let text = flattened(try playerManagerSource())
        XCTAssertTrue(text.contains("var engineIntendsPlayback: Bool { audioManager.intendsPlayback }"),
                      "PlayerManager must answer `engineIntendsPlayback` with the audio manager's intent")
        XCTAssertTrue(text.contains("var engineIsPlaying: Bool { audioManager.isPlaying }"),
                      "the jump's pause reads the sound as well as the intent (a part's end keeps the intent with the engine silenced)")
    }

    /// The run's own Pause and Play do not go through `PlayerManager.pause()` / `play()`, and the periodic push bails for a
    /// segment, so the widget would keep the state from before the run: both seam calls push it.
    func test_playerManager_pauseSegment_andResumeSegment_pushTheWidget() throws {
        let text = try playerManagerSource()
        let pause = flattened(try body(of: "    func pauseSegment() {", in: text))
        XCTAssertTrue(pause.contains("audioManager.pause()"), "pauseSegment() no longer pauses the engine: \(pause)")
        XCTAssertTrue(pause.hasSuffix("pushWidgetUpdate()"), "pauseSegment() must push the widget after the engine has paused: \(pause)")
        let resume = flattened(try body(of: "    func resumeSegment() {", in: text))
        XCTAssertTrue(resume.contains("audioManager.play()"), "resumeSegment() no longer plays the engine: \(resume)")
        XCTAssertTrue(resume.hasSuffix("pushWidgetUpdate()"), "resumeSegment() must push the widget after the engine has played: \(resume)")
    }

    /// Every route to Play ends in `AudioManager.play()` or `resumePlayback()` (the lock screen's and the car's go through
    /// `PlayerManager.play()`; the CarPlay row, the watch, the Live Activity, the widget, Siri and the media-intent fallback
    /// do not). So the engine asks the run too, whoever pressed. On the Mac a press is a command first: `play()` records it
    /// before any playback branch (`MacAutomaticPauseWiringGuardTests`), and the run's question comes after.
    /// Queue bootstrap may defer the command first; replay still reaches the same run interceptor before engine effects.
    func test_everyRouteToPlay_asksTheRun_atTheEngine() throws {
        let audio = try audioManagerSource()
        let gate = "if currentItem?.isPlaylistSegment == true, segmentPlayInterceptor?() == true {"
        let macCommand = "recordMacPlaybackCommand() "
        let rows: [(signature: String, prefix: String)] = [
            ("    func play() {", "if hasPendingListenerEpisodeSelection { invalidatePendingEpisodeWork() } "
                + "if queueRestorationState != .failed, deferPlaybackOperation({ $0.play() }) { deferredPlayGeneration = playEpisodeGeneration; return } " + macCommand + gate),
            ("    func resumePlayback(authorization: AgentCommandAuthorization? = nil) async {",
                "do { try await awaitQueueRestoration() } catch { return } "
                    + "guard authorization?.isCurrent != false else { return } " + gate),
        ]
        for row in rows {
            let flat = flattened(try body(of: row.signature, in: audio))
            XCTAssertTrue(flat.hasPrefix(row.prefix), "`\(row.signature)` must ask the segment driver after readiness, before engine effects: \(flat.prefix(160))")
        }
        XCTAssertTrue(flattened(try playerManagerSource()).contains(
            "audioManager.segmentPlayInterceptor = { [weak self] in self?.ultraRun?.interceptPlay() ?? false }"),
                      "PlayerManager no longer answers the engine's question with the run")
    }

    // MARK: - An interruption or a route change during the jump

    /// The interruption and route-change handlers decide on the engine's intent OR the segment driver's, and `PlayerManager`
    /// answers the driver's question with the run's jump: during the chime `wantsPlayback` is false and only the run knows it is
    /// playing.
    func test_theInterruptionAndRouteHandlers_askTheSegmentDriver_andPlayerManagerAnswersWithTheJump() throws {
        let audio = try audioManagerSource()
        XCTAssertTrue(flattened(audio).contains("@ObservationIgnored var segmentDriverIntendsPlayback: (() -> Bool)?"),
                      "AudioManager no longer declares the segment driver's question")
        let interruption = flattened(try body(of: "    func testableHandleInterruption(began: Bool, shouldResume: Bool = false) -> Bool {", in: audio))
        XCTAssertTrue(interruption.contains("wasPlayingBeforeInterruption = playbackIsIntended"),
                      "the interruption must record the engine's intent OR the driver's: \(interruption.prefix(200))")
        XCTAssertTrue(interruption.contains("if playbackIsIntended { pause() onEngineTransportEvent?(.interruptionBegan) }"),
                      "and pause on it (and tell the owner)")
        let route = flattened(try body(of: "    func testableHandleRouteChange(reason: AVAudioSession.RouteChangeReason) -> Bool {", in: audio))
        XCTAssertTrue(route.contains("routeChangeShouldPause(reason: reason), playbackIsIntended"),
                      "the route change must pause on the engine's intent OR the driver's: \(route.prefix(200))")
        let intended = flattened(try body(of: "    private var playbackIsIntended: Bool {", in: audio))
        XCTAssertEqual(intended, "wantsPlayback || segmentDriverIntendsPlayback?() == true")
        XCTAssertEqual(flattened(audio).components(separatedBy: "segmentDriverIntendsPlayback?()").count - 1, 1,
                       "the driver is asked in one place, so both handlers cannot drift apart")

        XCTAssertTrue(flattened(try playerManagerSource()).contains(
            "audioManager.segmentDriverIntendsPlayback = { [weak self] in self?.ultraRun?.isJumping == true }"),
                      "PlayerManager no longer answers the engine's question with the run's jump")
    }

    // MARK: - The playback clock across a session

    /// The session's stash carries the playback clock the listener's episode had once the session had set it aside, and the end
    /// of the session puts it back before it persists (the persisted stamp is what a relaunch reads). The snapshot is taken
    /// after the session's own pause (a real change to the episode that was playing), not before it.
    func test_audioManager_theSegmentSession_stashesAndRestoresThePlaybackClock() throws {
        let text = try audioManagerSource()
        let stash = flattened(try body(of: "struct SegmentSessionStash: Equatable {", in: text))
        XCTAssertTrue(stash.contains("let playbackEventTime: Date"), "the stash no longer carries the playback clock's stamp: \(stash)")
        XCTAssertTrue(stash.contains("let playbackObservedThisLaunch: Bool"), "the stash no longer carries the observed flag: \(stash)")
        XCTAssertTrue(stash.contains("let positionAwaitsObservation: Bool"),
                      "the stash no longer carries whether the parked playhead was heard: \(stash)")
        XCTAssertTrue(stash.contains("let adoptedAwaitingListener: AdoptedAwaitingListener?"),
                      "the stash no longer carries whether the parked episode was only adopted here: \(stash)")
        XCTAssertTrue(stash.contains("let parkedCompletion: UltraParkedCompletion"),
                      "the stash no longer carries what the hand-over owes the parked episode: \(stash)")

        let begin = flattened(try body(of: "    func beginSegmentSession(parkingCurrent: Bool = true) {", in: text))
        let pause = try XCTUnwrap(begin.range(of: "pause()"), "beginSegmentSession no longer pauses the playing episode")
        let snapshot = try XCTUnwrap(begin.range(of: "SegmentSessionStash(item: stashed, position: position, "
                                                    + "playbackEventTime: playbackEventTime, playbackObservedThisLaunch: playbackObservedThisLaunch, "
                                                    + "positionAwaitsObservation: positionAwaitsObservation, "
                                                    + "adoptedAwaitingListener: adoptedAwaitingListener, parkedCompletion: parkedCompletion)"),
                                     "beginSegmentSession must snapshot the clock into the stash: \(begin)")
        XCTAssertLessThan(pause.lowerBound, snapshot.lowerBound, "the snapshot is taken AFTER the session's own pause stamp")

        let end = flattened(try body(of: "    func endSegmentSession(restoringParked: Bool = true) {", in: text))
        let restoreTime = try XCTUnwrap(end.range(of: "playbackEventTime = stash.playbackEventTime"), "endSegmentSession must restore the stamp")
        let restoreFlag = try XCTUnwrap(end.range(of: "playbackObservedThisLaunch = stash.playbackObservedThisLaunch"),
                                        "endSegmentSession must restore the observed flag")
        let restoreHeard = try XCTUnwrap(end.range(of: "positionAwaitsObservation = stash.positionAwaitsObservation"),
                                         "endSegmentSession must restore whether the parked playhead was heard")
        // Only the parked episode's own return brings its marker back; an end that gives nothing back leaves none.
        let restoreAdopted = try XCTUnwrap(end.range(of: "adoptedAwaitingListener = stash.adoptedAwaitingListener"),
                                           "endSegmentSession must restore whether the parked episode was only adopted")
        let dropAdopted = try XCTUnwrap(end.range(of: "adoptedAwaitingListener = nil"),
                                        "an end that restores no parked episode must leave no adopt-only marker")
        let persist = try XCTUnwrap(end.range(of: "persistQueue()"))
        XCTAssertLessThan(restoreTime.lowerBound, persist.lowerBound, "restored before the queue persists the stamp")
        XCTAssertLessThan(restoreFlag.lowerBound, persist.lowerBound)
        XCTAssertLessThan(restoreHeard.lowerBound, persist.lowerBound)
        XCTAssertLessThan(restoreAdopted.lowerBound, persist.lowerBound)
        XCTAssertLessThan(dropAdopted.lowerBound, persist.lowerBound)
    }

    // MARK: - Scene phase (iOS only, before the sync is cancelled)

    func test_scenePhase_feedsTheSchedulerOnIOSOnly_andBeforeTheSyncIsCancelled() throws {
        let flat = flattened(try scenePhaseRegion())
        let feed = "#if os(iOS) switch newPhase { case .active: ultraStore.scheduler.setForeground(true) "
            + "case .background: ultraStore.scheduler.setForeground(false) default: break } #endif"
        let feedAt = try XCTUnwrap(flat.range(of: feed), "the iOS-only scene-phase feed of Ultra's scheduler is missing or changed")
        let cancelAt = try XCTUnwrap(flat.range(of: "podcastManager.cancelActiveSync()"))
        XCTAssertLessThan(feedAt.lowerBound, cancelAt.lowerBound,
                          "the scheduler must be backgrounded before the sync is cancelled: the cancelled pipeline's defer kicks it")
        XCTAssertEqual(try appSource().components(separatedBy: "setForeground(").count - 1, 3,
                       "only the two iOS scene-phase calls and the launch seed feed the flag: the Mac feeds it from the app delegate, never from scenePhase")

        // The launch phase. `.onChange(of: scenePhase, initial: false)` only reports transitions and the scheduler's flag
        // defaults to true, so a scene that connects in the background would let an enabled store ask. The root `.task` seeds the
        // flag from the real phase first, before the session answer (`refreshProEntitlementOnLaunch`) can enable the store.
        let body = flattened(try bodyRegion())
        let seed = ".task { #if os(iOS) ultraStore.scheduler.setForeground(scenePhase == .active) #endif"
        let seedAt = try XCTUnwrap(body.range(of: seed),
                                   "the root .task must open with the iOS-only seed of the scheduler's foreground flag from scenePhase")
        let startupSaveAt = try XCTUnwrap(body.range(of: "await performStartupSave()"))
        let sessionAt = try XCTUnwrap(body.range(of: "await refreshProEntitlementOnLaunch()"))
        XCTAssertLessThan(seedAt.upperBound, startupSaveAt.lowerBound, "the seed must come before performStartupSave()")
        XCTAssertLessThan(seedAt.upperBound, sessionAt.lowerBound, "the seed must come before refreshProEntitlementOnLaunch(), which can enable the store")
        XCTAssertFalse(body[seedAt.upperBound..<sessionAt.lowerBound].contains(".task {"),
                       "the seed and the session refresh must sit in the same .task")
    }

    // MARK: - BackgroundRefreshService

    func test_backgroundRefreshService_declaresTheScheduler_andItsConcurrencyCommentNamesIt() throws {
        let service = try source("YourPods/YourPods/Services/BackgroundRefreshService.swift")
        XCTAssertTrue(service.contains("var ultraScheduler: UltraRefreshScheduler?"), "BackgroundRefreshService does not hold the scheduler")
        let lines = service.components(separatedBy: "\n")
        let classLine = try XCTUnwrap(lines.firstIndex(where: { $0.contains("final class BackgroundRefreshService: @unchecked Sendable") }))
        let comment = lines[max(0, classLine - 3)...classLine].joined(separator: "\n")
        XCTAssertTrue(comment.contains("// Concurrency-safety:"), "the @unchecked Sendable justification moved out of range")
        XCTAssertTrue(comment.contains("ultraScheduler"), "the Concurrency-safety comment must name `ultraScheduler`")
    }
}
