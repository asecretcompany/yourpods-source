import XCTest
@testable import YourPods

/// The profile list protects the Ultra-only mode: "Set Active" on
/// the Ultra-only profile asks before it moves the library, a swipe that would sign the Ultra-only account out asks first, and the row
/// says what the profile is for. `ProfileSelectionView` cannot be driven from a unit test, so its wiring is read from the source, as
/// `UltraDeviceStateTests.test_removeProfiles_…` reads `removeProfiles`; the decisions it calls are driven for real.
@MainActor
final class UltraProfileListGuardTests: XCTestCase {

    private static let viewPath = "YourPods/YourPods/Views/ProfileSelectionView.swift"
    private static let yourPods = UltraOnlyWireWorld.yourPods
    private static let gPodder = UltraOnlyWireWorld.gPodder

    // MARK: - Source helpers

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The code with comments blanked and string text kept.
    private func code(_ path: String) throws -> String { String(SourceScanning.masked(try source(path), keepStrings: true)) }

    /// The text from `signature` through the brace that closes the first block after it, found by counting braces.
    private func body(of signature: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: signature), "no `\(signature)`")
        let open = try XCTUnwrap(text[start.lowerBound...].firstIndex(of: "{"), "`\(signature)` has no body")
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 { return String(text[start.lowerBound...index]) }
            }
            index = text.index(after: index)
        }
        throw NSError(domain: "UltraProfileListGuardTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "unclosed `\(signature)`"])
    }

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    private func flattened(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    // MARK: - Set Active on the Ultra-only profile

    /// `activateProfile` is the one chokepoint (the row's button, `EditProfileView`'s `onActivate` and the unlock sheet's continuation
    /// all reach it). Its first question is the policy's: the Ultra-only profile is never activated here, only offered the move. With
    /// no coordinator it logs and returns false: it never falls through to today's activation for that profile.
    func test_activateProfile_asksThePolicyFirst_andNeverActivatesTheUltraOnlyProfileItself() throws {
        let view = try code(Self.viewPath)
        let activate = try body(of: "private func activateProfile(_ profile: ServerProfile) async throws -> Bool {", in: view)
        let policy = try XCTUnwrap(activate.range(
            of: "UltraChoicePolicy.activation(of: profile, ultraOnly: playerManager.ultraDeviceState?.currentUltraOnlyAccount)"),
            "activateProfile asks the policy, with the mode in effect as the resolver reads it")
        let gate = try XCTUnwrap(activate.range(of: "SyncUnlockGate.needsUnlock("))
        let write = try XCTUnwrap(activate.range(of: "settings.activeProfileId = profile.id"))
        XCTAssertLessThan(policy.lowerBound, gate.lowerBound, "the policy comes before the Sync Unlock gate")
        XCTAssertLessThan(policy.lowerBound, write.lowerBound, "and before the profile is activated")

        let branch = try body(of: "== .confirmMove {", in: activate)
        XCTAssertTrue(flattened(branch).contains("return false"), "the confirm branch activates nothing: it returns false")
        for forbidden in ["setSyncClient(", "activeProfileId =", "switchActiveProfile(", "withDiscoveryBindingPublication(",
                          ".moveLibrary(", "syncActiveProfile()", "cancelActiveSync()"] {
            XCTAssertFalse(branch.contains(forbidden), "the confirm branch never does `\(forbidden)`")
        }
        XCTAssertTrue(branch.contains("profileAwaitingMove = profile"), "it remembers the profile for the alert")
        XCTAssertTrue(branch.contains("showMoveConfirmation = true"), "and shows the alert")
        // No coordinator: logged, false, and never today's path.
        let missing = try body(of: "guard playerManager.ultraMode != nil else {", in: branch)
        XCTAssertTrue(missing.contains(".error(\"⟦ULTRA⟧"), "a missing coordinator is an error in the log")
        XCTAssertTrue(flattened(missing).contains("return false"))
        let guardAt = try XCTUnwrap(branch.range(of: "guard playerManager.ultraMode != nil else {"))
        let remember = try XCTUnwrap(branch.range(of: "profileAwaitingMove = profile"))
        XCTAssertLessThan(guardAt.lowerBound, remember.lowerBound, "with no coordinator no alert is offered")
        // The host is read now, from the active profile: after the move the active profile is YourPods.
        XCTAssertTrue(branch.contains("moveSourceHost ="), "the source host is read before the move")
        XCTAssertLessThan(try XCTUnwrap(branch.range(of: "moveSourceHost =")).lowerBound, remember.lowerBound)
    }

    /// `.moveLibrary(profileID:` appears once in the file, inside the alert's confirm action. The alert asks with the source's host
    /// (or the Vault device line), its confirm is not destructive, Cancel changes nothing, and a server source then gets the notice that
    /// this app no longer updates that server. A failure's sentence goes to the status line through `moveFailureMessage(for:)`.
    func test_theMove_runsOnlyFromTheAlertsConfirmAction() throws {
        let view = try code(Self.viewPath)
        XCTAssertEqual(count(".moveLibrary(profileID:", in: view), 1, "the move is started from one place")
        let alertAt = try XCTUnwrap(view.range(of: ".alert(Text(UltraChoiceCopy.activateTitle)"), "the alert's title is activateTitle")
        let actions = try body(of: ".alert(Text(UltraChoiceCopy.activateTitle)", in: view)
        XCTAssertEqual(count(".moveLibrary(profileID:", in: actions), 1, "and that place is the alert's actions")
        let confirm = try body(of: "Button {", in: actions)
        XCTAssertTrue(confirm.contains(".moveLibrary(profileID:"), "inside the confirm button's action")
        XCTAssertTrue(flattened(actions).contains("} label: { Text(UltraChoiceCopy.activateConfirm) }"), "whose label is activateConfirm")
        XCTAssertFalse(actions.contains(".destructive"), "moving the library is not destructive")
        XCTAssertTrue(flattened(actions).contains("Button(\"Cancel\", role: .cancel) { profileAwaitingMove = nil }"),
                      "Cancel forgets the profile and changes nothing else")
        let flatConfirm = flattened(confirm)
        XCTAssertTrue(flatConfirm.contains("do throws(UltraModeCoordinator.Failure) {"), "the failure is the coordinator's typed one")
        XCTAssertTrue(flatConfirm.contains("syncStatusMessage = Self.moveFailureMessage(for: error)"),
                      "a failure's sentence (none for busy or not needed) replaces this tap's own progress line")
        XCTAssertFalse(confirm.contains("syncActiveProfile()"), "the coordinator already ran the one sync")
        XCTAssertFalse(confirm.contains("loadProfiles()"), "nothing is repaired after a move")
        // The host was read before the move and is captured before the await.
        let host = try XCTUnwrap(confirm.range(of: "let host = moveSourceHost"))
        let move = try XCTUnwrap(confirm.range(of: ".moveLibrary(profileID:"))
        XCTAssertLessThan(host.lowerBound, move.lowerBound)
        XCTAssertTrue(flatConfirm.contains("if let host { movedFromHost = host"), "a server source gets the moved notice")

        let message = String(view[alertAt.lowerBound...].prefix(3_000))
        XCTAssertTrue(message.contains("Text(UltraChoiceCopy.activateBody(host: host))"), "the body names the source's host")
        XCTAssertTrue(message.contains("Text(UltraChoiceCopy.activateBodyVault(SyncChoiceDevice.current))"),
                      "or, for Vault, the device line")
        XCTAssertEqual(count("UltraMovedNotice(host: ", in: view), 1, "the moved notice is shown from this screen")
        let notice = flattened(String(view[try XCTUnwrap(view.range(of: "UltraMovedNotice(host: ")).lowerBound...].prefix(400)))
        XCTAssertTrue(notice.contains("#if os(macOS) .frame(minWidth: 480, minHeight: 560) #endif"), "sized on the Mac, as the mode sheet")
    }

    /// What the status line says after a failed move: nothing for a second tap while one runs or a move no longer needed, and every
    /// other failure's own sentence.
    func test_moveFailureMessage_table() {
        let failed = String(localized: UltraChoiceCopy.moveFailed)
        let rows: [(failure: UltraModeCoordinator.Failure, expected: String?)] = [
            (.busy, nil),
            (.notNeeded, nil),
            (.refused(.activeSyncIsOnTheSameServer), failed),
            (.needsSyncUnlockAcknowledged, failed),
            (.signInAgain, String(localized: UltraChoiceCopy.signInAgain)),
            (.wrongPassword, String(localized: UltraChoiceCopy.wrongPassword)),
            (.upload(.uploadFailed("x")), failed),
            (.upload(.uploadPending), failed),
            (.profileNotFound, failed),
            (.syncLocked, failed),
            (.stopped, failed),
        ]
        for row in rows {
            XCTAssertEqual(ProfileSelectionView.moveFailureMessage(for: row.failure), row.expected, "\(row.failure)")
        }
    }

    /// The policy as the list asks it, with the resolver's mode in effect. The last row is the dead end deleting the active gPodder
    /// profile can leave (only the Ultra-only profile remained, so nothing was promoted and no profile is active): "Set Active" still
    /// confirms the move, never today's path, and the move then fails with `profileNotFound` (`UltraModeCoordinatorTests`), which the
    /// status line says. Reported as a concern; the listener can delete the profile, or add a sync profile, to get out.
    func test_activation_asksForTheMove_onlyForTheProfileTheModeIsInEffectFor() {
        let vault = UltraOnlyWireWorld.vault
        let rows: [(name: String, world: UltraOnlyWireWorld, profile: ServerProfile, expected: UltraChoicePolicy.Activation)] = [
            ("mode in effect beside gPodder", .ultraOnly(active: Self.gPodder), Self.yourPods, .confirmMove),
            ("mode in effect beside Vault", .ultraOnly(active: vault), Self.yourPods, .confirmMove),
            ("mode in effect, another profile", .ultraOnly(active: vault), Self.gPodder, .asToday),
            ("mode absent", UltraOnlyWireWorld(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: nil), Self.yourPods,
             .asToday),
            ("mode in effect, no profile active", UltraOnlyWireWorld(active: nil, saved: [Self.yourPods], mode: Self.yourPods.id),
             Self.yourPods, .confirmMove),
        ]
        for row in rows {
            let resolver = row.world.resolver()
            XCTAssertEqual(UltraChoicePolicy.activation(of: row.profile, ultraOnly: resolver.ultraOnlyAccount), row.expected, row.name)
        }
    }

    // MARK: - A stored mode never names the active profile

    /// What the app's hooks record while a test drives them.
    @MainActor
    private final class HookLog {
        var syncClientChanges = 0
        /// The stored mode right after the hook's first line ran, at each fire.
        var modeAtSyncClientChange: [String?] = []
        /// The wired client at each fire.
        var wiredAtSyncClientChange: [(any SyncClient)?] = []
        var modeChanges = 0
    }

    /// `YourPodsApp.init`'s `player.onSyncClientChanged` and `ultraAccounts.onChange`, over the coordinator rig's real parts with a
    /// player attached (so `setSyncClient` reaches the hook) and the coordinator held by the player, as the app holds it. The Ultra
    /// store is left out: it reads the hooks and writes nothing that sync reads. `UltraAppWiringTests` pins the app's lines.
    private func installAppHooks(_ rig: CoordinatorRig) async throws -> HookLog {
        try await rig.attachPlayer()
        rig.runSync = {}
        let player = try XCTUnwrap(rig.player)
        player.ultraMode = rig.coordinator
        let log = HookLog()
        let settings = rig.settings
        let resolver = try XCTUnwrap(rig.resolver)
        let entitlements = rig.entitlements
        let manager = rig.manager
        player.onSyncClientChanged = {
            YourPodsApp.clearStoredModeNamingTheActiveProfile(activeProfileID: settings.activeProfileId, accounts: resolver)
            log.syncClientChanges += 1
            log.modeAtSyncClientChange.append(settings.ultraOnlyProfileID)
            log.wiredAtSyncClientChange.append(manager.currentSyncClient)
        }
        resolver.onChange = { [weak player, unowned rig] change in
            if change == .mode {
                entitlements.ultraOnlyModeDidChange()
                log.modeChanges += 1
                rig.mark(settings.ultraOnlyProfileID == nil ? "modeCleared" : "modeSet")
            }
            player?.ultraMode?.noteChanged()
        }
        return log
    }

    private static let library = ["https://feeds.example.com/one.xml", "https://feeds.example.com/two.xml"]

    /// The hook's new first line fires synchronously inside the move's publication (`activatePromotedProfile` →
    /// `setSyncClient` → `onSyncClientChanged`) and re-enters the gate through the resolver's `onChange`. One real move with the
    /// app's hooks installed: the switch is published once, the YourPods client it wired is the one still wired and is not paused,
    /// the stored mode is gone by the end of that first fire, and the coordinator's own clear afterwards changes nothing more.
    ///
    /// The hooks are `installAppHooks`'s closures, which MIRROR the app's (`YourPodsApp.init` cannot run in a test); only the clear
    /// itself is the app's own helper. Drift between the mirror and the app is guarded by the string rows in `UltraAppWiringTests`
    /// (`player.onSyncClientChanged` and `ultraAccounts.onChange`), not by this test.
    func test_theMovesSwitch_clearsTheModeInsideItsPublication_once_andLeavesTheNewClientWired() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try rig.setLibrary(Self.library, of: rig.gPodder.id)
        rig.purchaseSyncUnlock()
        let log = try await installAppHooks(rig)
        let revision = rig.coordinator.revision

        try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)

        XCTAssertEqual(log.syncClientChanges, 1, "the switch is published once: nothing re-wired or paused the new client")
        XCTAssertEqual(log.modeAtSyncClientChange, [nil], "the hook's first line cleared the mode inside the move's publication")
        XCTAssertEqual(log.modeChanges, 1, "one mode change: the coordinator's later clearUltraOnly() is a no-op")
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertFalse(rig.manager.isSyncPaused, "the gate re-applied by the clear left the YourPods client admitted")
        let wired = try XCTUnwrap(rig.manager.currentSyncClient as? YourPodsProClient, "the YourPods client is wired")
        XCTAssertTrue(log.wiredAtSyncClientChange.first.flatMap { $0 as? YourPodsProClient } === wired,
                      "the client the switch wired is the one still wired")
        let order = rig.order
        let cleared = try XCTUnwrap(order.firstIndex(of: "modeCleared"))
        let session = try XCTUnwrap(order.firstIndex(of: "POST /auth/session"))
        XCTAssertLessThan(cleared, session, "cleared at the switch, before the coordinator settles the account")
        XCTAssertGreaterThan(rig.coordinator.revision, revision, "the coordinator heard the change")
    }

    /// The case the line exists for: a stored mode that is not in effect (the excluded same-server combination, where "Set Active" on
    /// the YourPods profile goes as today) names the profile that then becomes active, and is cleared, so a later switch to a gPodder
    /// profile cannot bring it back into effect with no warning ever shown. Also through the pause path: a locked account's client is
    /// refused and suspended, the hook fires from the suspension, and the re-entry through the gate ends after one more pause.
    func test_aStoredModeNamingTheProfileThatBecomesActive_isCleared_soNoLaterSwitchRevivesIt() async throws {
        for locked in [false, true] {
            let name = locked ? "locked account (pause path)" : "as today"
            let rig = try CoordinatorRig(test: self, active: .ownServerGPodder, saved: [.ownServerGPodder, .yourPods, .gPodder],
                                         modeSet: true)
            if locked { rig.entitlements.recordAccountLocked(account: CoordinatorRig.email) }
            let log = try await installAppHooks(rig)
            XCTAssertNil(rig.resolver.ultraOnlyAccount, "\(name): precondition, the excluded combination: stored, not in effect")
            XCTAssertEqual(UltraChoicePolicy.activation(of: rig.yourPods, ultraOnly: rig.resolver.ultraOnlyAccount), .asToday, name)

            // `activateProfile`'s steps, as today: the id, the profile's scope, then its client.
            rig.settings.activeProfileId = rig.yourPods.id
            rig.manager.switchActiveProfile(to: rig.yourPods.id)
            rig.wireYourPodsClient()

            XCTAssertNil(rig.settings.ultraOnlyProfileID, "\(name): the stored mode named the active profile and is cleared")
            XCTAssertEqual(log.modeChanges, 1, name)
            XCTAssertEqual(log.modeAtSyncClientChange.first ?? "unfired", nil, "\(name): cleared at the first fire")
            XCTAssertEqual(rig.manager.isSyncPaused, locked, name)
            XCTAssertEqual(log.syncClientChanges, locked ? 2 : 1, "\(name): the gate's re-entry ends")

            rig.settings.activeProfileId = rig.gPodder.id
            XCTAssertNil(rig.resolver.ultraOnlyAccount, "\(name): a later switch to gPodder does not bring the mode back")
        }
    }

    /// At launch (a kill between a move's switch and the coordinator's clear): the launch client is attached before
    /// `player.onSyncClientChanged` exists, so the app runs the same check once itself. A stored mode naming the active profile is
    /// cleared; one naming an inactive profile is the mode in effect and is kept.
    func test_theLaunchCheck_clearsOnlyAStoredModeNamingTheActiveProfile() {
        let rows: [(name: String, world: UltraOnlyWireWorld, expected: String?, changes: Int)] = [
            ("stored mode names the active profile", UltraOnlyWireWorld(active: Self.yourPods, saved: [Self.gPodder, Self.yourPods],
                                                                        mode: Self.yourPods.id), nil, 1),
            ("stored mode names an inactive profile: in effect, kept", .ultraOnly(active: Self.gPodder), Self.yourPods.id, 0),
            ("mode absent", UltraOnlyWireWorld(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: nil), nil, 0),
            ("no active profile", UltraOnlyWireWorld(active: nil, saved: [Self.yourPods], mode: Self.yourPods.id), Self.yourPods.id, 0),
        ]
        for row in rows {
            let resolver = row.world.resolver()
            var changes = 0
            resolver.onChange = { if $0 == .mode { changes += 1 } }
            YourPodsApp.clearStoredModeNamingTheActiveProfile(activeProfileID: row.world.active?.id, accounts: resolver)
            XCTAssertEqual(row.world.mode, row.expected, row.name)
            XCTAssertEqual(changes, row.changes, row.name)
        }
    }

    // MARK: - Swipe-delete

    /// A swipe asks first only when it would retire the Ultra-only account (`accountToRetire(removing:)` non-nil for the
    /// swiped rows): "Delete Profile?" with `deleteBody`, Cancel or a destructive Delete of the profiles swiped. Every other swipe
    /// deletes at once, as today. The account is read for the swiped rows, before anything is removed.
    func test_theSwipeDelete_confirmsOnlyTheUltraOnlyProfile() throws {
        let view = try code(Self.viewPath)
        let onDelete = try body(of: ".onDelete { indexSet in", in: view)
        let ask = try XCTUnwrap(onDelete.range(of: ".accountToRetire(removing: swiped)"), "the swipe asks about the swiped rows")
        let delete = try XCTUnwrap(onDelete.range(of: "deleteProfiles(at: indexSet)"), "and otherwise deletes them as today")
        XCTAssertLessThan(ask.lowerBound, delete.lowerBound)
        let confirm = try body(of: "if playerManager.ultraDeviceState?.accountToRetire(removing: swiped) != nil {", in: onDelete)
        XCTAssertTrue(confirm.contains("profilesAwaitingDeletion = swiped.map(\\.id)"), "the swiped profiles are remembered by id")
        XCTAssertTrue(confirm.contains("showUltraDeleteConfirmation = true"))
        for forbidden in ["deleteProfiles(", "removeProfiles(", "runProfileAction"] {
            XCTAssertFalse(confirm.contains(forbidden), "nothing is deleted before the listener confirms: \(forbidden)")
        }

        let alertAt = try XCTUnwrap(view.range(of: ".alert(\"Delete Profile?\", isPresented: $showUltraDeleteConfirmation)"))
        let actions = flattened(try body(of: ".alert(\"Delete Profile?\", isPresented: $showUltraDeleteConfirmation)", in: view))
        XCTAssertTrue(actions.contains("Button(\"Cancel\", role: .cancel) { profilesAwaitingDeletion = [] }"), "Cancel deletes nothing")
        XCTAssertTrue(actions.contains("Button(\"Delete\", role: .destructive) {"), "the delete is destructive")
        XCTAssertTrue(actions.contains("runProfileAction { try await removeProfiles(ids) }"), "and removes the swiped profiles")
        let message = flattened(String(view[alertAt.lowerBound...].prefix(1_200)))
        XCTAssertTrue(message.contains("} message: { Text(UltraChoiceCopy.deleteBody) }"), "its message is deleteBody")
    }

    // MARK: - The row and the edit screen

    /// Both call sites are told whether their profile is the one the mode is in effect for. The row's caption then reads "Used for
    /// Ultra only" in place of "YourPods Sync · name", inside the text group VoiceOver reads as one label; the edit screen's "Delete
    /// Profile?" message appends `deleteBody` to today's sentence (one `Text`, no new catalog key).
    func test_theRowAndTheEditScreen_areToldWhetherTheProfileIsUltraOnly() throws {
        let view = try code(Self.viewPath)
        let flat = flattened(view)
        XCTAssertTrue(flat.contains("private var ultraOnlyProfileID: String? { "
                                    + "playerManager.ultraDeviceState?.currentUltraOnlyAccount?.profileID }"), "read from the resolver")
        XCTAssertEqual(count("isUltraOnly: ultraOnlyProfileID == profile.id", in: flat), 2, "the row and the edit screen")
        let list = try body(of: "ForEach(profiles) { profile in", in: view)
        XCTAssertEqual(count("isUltraOnly: ultraOnlyProfileID == profile.id", in: flattened(list)), 2, "both in the profile list")

        let row = try body(of: "private struct ProfileRow: View {", in: view)
        XCTAssertTrue(row.contains("var isUltraOnly: Bool = false"))
        let flatRow = flattened(row)
        XCTAssertTrue(flatRow.contains("if isUltraOnly { Text(UltraChoiceCopy.status)"), "the caption says what the profile is for")
        XCTAssertTrue(flatRow.contains("} else { Text(\"YourPods Sync · \\(profile.proProfileName)\")"), "otherwise as today")
        // The status is one of the texts in `details`; only the Ultra-only row reads them as one label, so its label includes the
        // status, the Set Active button after the Spacer stays its own element, and every other row keeps today's tree.
        let details = flattened(try body(of: "private var details: some View {", in: row))
        XCTAssertTrue(details.contains("if isUltraOnly { Text(UltraChoiceCopy.status)"))
        let grouping = try XCTUnwrap(flatRow.range(of: "if isUltraOnly { details .accessibilityElement(children: .combine) } else { details }"),
                                     "only the Ultra-only row's texts are combined")
        let spacer = try XCTUnwrap(flatRow.range(of: "Spacer()"))
        XCTAssertLessThan(grouping.lowerBound, spacer.lowerBound, "the Set Active button is outside the combined label")
        XCTAssertEqual(count(".accessibilityElement(", in: row), 1, "no other row changes its accessibility tree")

        let edit = try body(of: "struct EditProfileView: View {", in: view)
        XCTAssertTrue(edit.contains("var isUltraOnly: Bool = false"))
        let alertAt = try XCTUnwrap(edit.range(of: ".alert(\"Delete Profile?\", isPresented: $showDeleteConfirmation)"))
        let message = flattened(String(edit[alertAt.lowerBound...].prefix(1_200)))
        XCTAssertTrue(message.contains("if isUltraOnly { Text(verbatim: String(localized: \"This will remove \\\"\\(profile.name)\\\" "
                                       + "and its saved credentials. This cannot be undone.\") + \" \" + String(localized: UltraChoiceCopy.deleteBody)) }"),
                      "the Ultra-only profile's message appends deleteBody to today's sentence")
        XCTAssertTrue(message.contains("else { Text(\"This will remove \\\"\\(profile.name)\\\" and its saved credentials. This cannot be undone.\") }"),
                      "every other profile's message is today's")
        XCTAssertEqual(count("UltraChoiceCopy.deleteBody", in: view), 2, "the swipe's alert and the edit screen's")
    }

    // MARK: - Every path that makes a profile active

    private static let productionRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication",
                                          "YourPodsMenuBarKit"]

    /// Every production write of the active profile id, by file, at this branch. Why none can make the Ultra-only profile active
    /// without the move's confirmation:
    /// - `ProfileSelectionView` (4): `activateProfile` asks `UltraChoicePolicy.activation` first; `wireActiveProfile` re-wires the
    ///   profile already active; `commitProfile` activates only a new Vault profile (`addLocalProfile`) or re-wires the active profile
    ///   being edited; `removeProfiles` promotes from `promotableProfiles`, which holds the Ultra-only profile back.
    /// - `PodcastManager` (3): `activatePromotedProfile`'s settings write and its fallback write (the Vault promotions convert the
    ///   Vault profile; the move is the confirmed one), and `runAsVaultAfterActiveProfileRemoval` (nil).
    /// - `UltraModeCoordinator` (2): `switchToSyncProfile`'s switch (never a YourPods profile on a server, and it sets the mode) and
    ///   its restore of the profile that was active.
    /// - `OnboardingView` (2): `createVaultProfile` (a new Vault profile) and the setup undo (nil).
    /// - `SyncSetupConnector` (1): `activate`, for the profile the flow just saved under a new id (the flow refuses a second
    ///   YourPods account).
    /// - `SettingsManager` (1): the property's own store.
    private static let knownActiveProfileIDWriters: [String: Int] = [
        "YourPods/YourPods/Views/ProfileSelectionView.swift": 4,
        "YourPods/YourPods/State/PodcastManager.swift": 3,
        "YourPods/YourPods/State/Ultra/UltraModeCoordinator.swift": 2,
        "YourPods/YourPods/Views/OnboardingView.swift": 2,
        "YourPods/YourPods/Services/Sync/SyncSetupConnector.swift": 1,
        "YourPods/YourPods/State/SettingsManager.swift": 1,
    ]

    /// An assignment to `activeProfileId` (not a comparison), or a defaults write or removal under its key.
    private static let activeProfileIDWrite =
        #"activeProfileId\s*=(?!=)|\.set\([^\n]*forKey:\s*"activeProfileId"|removeObject\(forKey:\s*"activeProfileId""#

    private static func activeProfileIDWrites(in source: String) -> Int {
        let code = String(SourceScanning.masked(source, keepStrings: true))
        guard let regex = try? NSRegularExpression(pattern: activeProfileIDWrite) else { return -1 }
        return regex.numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code))
    }

    /// A new writer of the active profile id fails here: decide whether it can make the Ultra-only profile active without the move's
    /// confirmation, then add it with its reason above.
    func test_everyWriterOfTheActiveProfileID_isAKnownOne() throws {
        var found: [String: Int] = [:]
        for file in try SourceScanning.swiftSources(under: Self.productionRoots) {
            let count = Self.activeProfileIDWrites(in: file.text)
            if count != 0 { found[file.path] = count }
        }
        XCTAssertEqual(found, Self.knownActiveProfileIDWriters, "the active profile id has a new writer, or a known one moved")
    }

    /// The private helpers behind those writes, by how often each file names them: a new caller is a new path to the same write.
    func test_theActivationHelpers_haveTheirKnownCallersOnly() throws {
        let rows: [(path: String, needle: String, expected: Int, why: String)] = [
            ("YourPods/YourPods/Views/ProfileSelectionView.swift", "activateProfile(", 4,
             "its definition, the row's Set Active, the edit screen's onActivate and the unlock sheet's continuation"),
            ("YourPods/YourPods/Views/ProfileSelectionView.swift", "activate: true", 1, "only addLocalProfile activates a commit"),
            ("YourPods/YourPods/State/PodcastManager.swift", "activatePromotedProfile(", 4,
             "its definition, the two Vault promotions and the confirmed move"),
            ("YourPods/YourPods/Services/Sync/SyncSetupConnector.swift", "await activate(", 2, "a new gPodder or YourPods profile"),
            ("YourPods/YourPods/State/Ultra/UltraModeCoordinator.swift", "switchToSyncProfile(", 2, "its definition and useForUltraOnly"),
        ]
        for row in rows {
            let code = String(SourceScanning.masked(try source(row.path), keepStrings: true))
            XCTAssertEqual(count(row.needle, in: code), row.expected, "\(row.path) `\(row.needle)`: \(row.why)")
        }
    }

    /// Control: what the writer scan counts.
    func test_theWriterScan_countsWritesOnly() {
        let rows: [(source: String, expected: Int)] = [
            ("settings.activeProfileId = profile.id", 1),
            ("settingsManager.activeProfileId=nil", 1),
            (#"UserDefaults.standard.set(profile.id, forKey: "activeProfileId")"#, 1),
            (#"defaults.removeObject(forKey: "activeProfileId")"#, 1),
            ("if settings.activeProfileId == profile.id {}", 0),
            ("guard settings.activeProfileId != oldID else { return }", 0),
            (#"let id = UserDefaults.standard.string(forKey: "activeProfileId")"#, 0),
            ("// settings.activeProfileId = profile.id", 0),
        ]
        for row in rows {
            XCTAssertEqual(Self.activeProfileIDWrites(in: row.source), row.expected, row.source)
        }
    }

    // MARK: - Fix round 1: where the move runs, and what it locks

    /// Important 1: confirming from the pushed edit screen goes back to the list first, so the progress line, a failure's sentence
    /// and the moved notice are all on the screen the listener is looking at. Cancel leaves the edit screen where it is.
    func test_confirmingFromTheEditScreen_popsToTheListBeforeTheMove() throws {
        let view = try code(Self.viewPath)
        let actions = try body(of: ".alert(Text(UltraChoiceCopy.activateTitle)", in: view)
        let confirm = try body(of: "Button {", in: actions)
        let pop = try XCTUnwrap(confirm.range(of: "editScreenPopRequest += 1"), "the confirm asks the edit screen to go")
        let move = try XCTUnwrap(confirm.range(of: ".moveLibrary(profileID:"))
        XCTAssertLessThan(pop.lowerBound, move.lowerBound, "before the move starts")
        XCTAssertEqual(count("editScreenPopRequest += 1", in: view), 1, "only the confirm pops; Cancel does not")
        XCTAssertTrue(flattened(try body(of: "ForEach(profiles) { profile in", in: view)).contains("popRequest: editScreenPopRequest"),
                      "the edit screen is handed the request")
        let edit = try body(of: "struct EditProfileView: View {", in: view)
        XCTAssertTrue(edit.contains("var popRequest: Int = 0"))
        XCTAssertTrue(flattened(edit).contains(".onChange(of: popRequest) { _, _ in dismiss() }"), "and goes back to the list")
    }

    /// While a move runs, the list cannot abort it: Set Active, swipe-delete, the edit link and Done are disabled and the screen cannot
    /// be swiped away, so the moved notice (the only place that says this app no longer updates the old server) is not lost. The
    /// progress line is set only once the call is this tap's own: with another Ultra change running the tap starts nothing, and no
    /// `await` stands between setting the line and the call.
    func test_whileAMoveRuns_theListIsLocked_andTheProgressLineIsThisTapsOwn() throws {
        let view = try code(Self.viewPath)
        let flat = flattened(view)
        XCTAssertTrue(flat.contains("private var isMoving: Bool { isMovingHere || playerManager.ultraMode?.isWorking == true }"))
        let list = flattened(try body(of: "ForEach(profiles) { profile in", in: view))
        XCTAssertTrue(list.contains(".disabled(isMoving)"), "Set Active and the edit link")
        XCTAssertTrue(list.contains(".deleteDisabled(isMoving)"), "swipe-delete")
        XCTAssertTrue(flat.contains(".interactiveDismissDisabled(isMoving)"), "the screen cannot be swiped away")
        XCTAssertTrue(flat.contains(".disabled((isOnboarding && profiles.isEmpty) || isMoving)"), "nor closed with Done")

        let actions = try body(of: ".alert(Text(UltraChoiceCopy.activateTitle)", in: view)
        let confirm = try body(of: "Button {", in: actions)
        let busy = try XCTUnwrap(confirm.range(of: "guard !coordinator.isWorking else {"), "another Ultra change running: nothing starts")
        let line = try XCTUnwrap(confirm.range(of: "syncStatusMessage = String(localized: UltraChoiceCopy.working)"))
        let call = try XCTUnwrap(confirm.range(of: "try await coordinator.moveLibrary(profileID:"))
        XCTAssertLessThan(busy.lowerBound, line.lowerBound)
        XCTAssertLessThan(line.lowerBound, call.lowerBound)
        XCTAssertFalse(confirm[line.upperBound..<call.lowerBound].contains("await"), "no suspension between the line and the call")
        XCTAssertTrue(flattened(confirm).contains("isMovingHere = true defer { isMovingHere = false }"))
    }

    /// The moved notice is never dropped: if another sheet is up when the move finishes, it is presented when that sheet goes.
    func test_theMovedNotice_waitsForAnotherSheet_neverDropped() throws {
        let view = try code(Self.viewPath)
        let flat = flattened(view)
        XCTAssertTrue(flat.contains("if let host { movedFromHost = host; movedNoticePending = true; presentMovedNoticeIfFree() }"))
        let present = flattened(try body(of: "private func presentMovedNoticeIfFree() {", in: view))
        XCTAssertTrue(present.contains("guard movedNoticePending, !showAddAccount, !showUnlock, !showConnectToSync else { return }"))
        XCTAssertTrue(present.contains("movedNoticePending = false showsMovedNotice = true"))
        XCTAssertTrue(flat.contains(".onChange(of: showAddAccount || showUnlock || showConnectToSync) { _, _ in presentMovedNoticeIfFree() }"),
                      "a sheet going presents the waiting notice")
    }

    /// Every production root: a new caller of the move fails here.
    func test_theMove_hasItsKnownCallersOnly_acrossEveryRoot() throws {
        var moves = 0
        var library = 0
        for file in try SourceScanning.swiftSources(under: Self.productionRoots) {
            let code = String(SourceScanning.masked(file.text))
            moves += count(".moveLibrary(profileID:", in: code)
            library += count("moveLibraryToYourPods(", in: code)
        }
        XCTAssertEqual(moves, 3, "the profile list's alert, the mode sheet's Move, and the setup connector's moveTheLibrary (the .moveLibrary target and .newProfile with the account's profile saved)")
        XCTAssertEqual(library, 2, "its definition and UltraModeCoordinator.moveLibrary")
    }
}
