import Observation
import XCTest
@testable import YourPods

/// The Ultra choice screen: what it draws as plain values, what its sheet's model does with the listener's tap, and the
/// source rules no test can reach through SwiftUI. Nothing presents the screen to a listener yet, so there is no UI test: the
/// layout table and the model are where its behaviour is held, and the simulator shots are where its look is checked.
@MainActor
final class UltraChoiceScreenTests: XCTestCase {

    // MARK: - Layout

    private typealias Option = UltraChoiceLayout.Option

    private static let host = "cloud.example.com"

    /// - Parameter saved: a YourPods profile is already saved, so the move is `.migrate` (defaults to `switchBack`). The mode in effect
    ///   has a saved profile whose move is not a switch back.
    private func offer(_ sync: UltraChoiceOffer.CurrentSync = .server(host: UltraChoiceScreenTests.host), keepAllowed: Bool = true,
                       needsUnlock: Bool = false, switchBack: Bool = false, saved: Bool? = nil) -> UltraChoiceOffer {
        UltraChoiceOffer(email: "listener@example.com", currentSync: sync,
                         move: sync == .vault && !(saved ?? switchBack) ? .promoteVault(profileID: "vault") : .migrate,
                         keepAllowed: keepAllowed, keepNeedsSyncUnlock: needsUnlock, moveIsSwitchBack: switchBack,
                         preselected: !keepAllowed || sync == .vault ? .move : .keep, dismissalKeeps: false)
    }

    private func text(_ resource: LocalizedStringResource) -> String { String(localized: resource) }

    private func keep(_ title: String, _ lines: [String], unlock: Bool = false) -> Option {
        Option(choice: .keep, title: title, lines: lines, showsWhatThisMeans: true, showsUnlock: unlock)
    }

    private func move(_ lines: [String], title: String = "Move my library to YourPods") -> Option {
        Option(choice: .move, title: title, lines: lines, showsWhatThisMeans: false, showsUnlock: false)
    }

    func test_layout_table() {
        let keepDetail = text(UltraChoiceCopy.keepDetail)
        let moveDetail = text(UltraChoiceCopy.moveDetail)
        let untouched = "Nothing on \(Self.host) is changed or deleted."
        let vaultWhy = text(UltraChoiceCopy.moveVaultWhy)
        let onlyMove = text(UltraChoiceCopy.onlyMove(host: Self.host))
        let needsUnlock = text(UltraChoiceCopy.needsUnlock(host: Self.host))
        let serverKeep = keep("Keep syncing with \(Self.host)", [keepDetail])
        let serverMove = move([moveDetail, untouched])
        let vaultMove = move([moveDetail, vaultWhy])

        let rows: [(name: String, offer: UltraChoiceOffer, selection: UltraChoice?, device: SyncChoiceDevice, modeInEffect: Bool,
                    options: [Option], selected: UltraChoice)] = [
            ("a server: Keep first and preselected, the move reassures about the server", offer(), nil, .iPhone, false,
             [serverKeep, serverMove], .keep),
            ("a server whose keep needs Sync Unlock: the warning ends Keep's lines, and its button shows", offer(needsUnlock: true), nil, .iPhone, false,
             [keep("Keep syncing with \(Self.host)", [keepDetail, needsUnlock], unlock: true), serverMove], .keep),
            ("Vault on an iPhone: Move first and preselected, with its reason", offer(.vault), nil, .iPhone, false,
             [vaultMove, keep("Keep my library on this iPhone", [keepDetail])], .move),
            ("Vault on an iPad", offer(.vault), nil, .iPad, false,
             [vaultMove, keep("Keep my library on this iPad", [keepDetail])], .move),
            ("Vault on a Mac", offer(.vault), nil, .mac, false,
             [vaultMove, keep("Keep my library on this Mac", [keepDetail])], .move),
            ("switching back (a saved YourPods profile): the move's title changes, nothing else", offer(switchBack: true), nil, .iPhone, false,
             [serverKeep, move([moveDetail, untouched], title: "Switch back to YourPods sync")], .keep),
            ("Keep not allowed (the same server): only Move, under the reason", offer(keepAllowed: false), nil, .iPhone, false,
             [move([onlyMove, moveDetail])], .move),
            ("Keep not allowed, though it would need Sync Unlock: no warning and no button anywhere",
             offer(keepAllowed: false, needsUnlock: true), nil, .iPhone, false, [move([onlyMove, moveDetail])], .move),
            ("Vault with Keep not allowed (not a state the policy makes): the layout is still total",
             offer(.vault, keepAllowed: false), nil, .iPhone, false, [vaultMove], .move),
            // With the mode in effect the listener kept their sync and never synced with YourPods, so the policy
            // never offers a switch back here: the move keeps its own title.
            ("the mode already in effect (a server): only Move, a move rather than a switch back", offer(saved: true), nil, .iPhone,
             true, [move([moveDetail, untouched])], .move),
            ("the mode already in effect (Vault): only Move", offer(.vault, saved: true), nil, .iPhone, true,
             [move([moveDetail, vaultWhy])], .move),
            // The warning belongs to Keep, so with Keep not on offer there is none, though keeping would need Sync Unlock.
            ("the mode in effect, though keeping would need Sync Unlock: no warning and no button", offer(needsUnlock: true, saved: true),
             nil, .iPhone, true, [move([moveDetail, untouched])], .move),
            ("the listener's own pick is honoured", offer(), .move, .iPhone, false, [serverKeep, serverMove], .move),
            ("a pick of Keep that is not offered falls back to Move", offer(keepAllowed: false), .keep, .iPhone, false,
             [move([onlyMove, moveDetail])], .move),
            ("a pick of Keep with the mode in effect falls back to Move", offer(saved: true), .keep, .iPhone, true,
             [move([moveDetail, untouched])], .move),
        ]
        for row in rows {
            let layout = UltraChoiceLayout.make(offer: row.offer, selection: row.selection, device: row.device, modeInEffect: row.modeInEffect)
            XCTAssertEqual(layout.options, row.options, row.name)
            XCTAssertEqual(layout.selection, row.selected, row.name)
        }
    }

    /// The hint of an option is its detail lines, so a listener hears the warning with the Keep option and not as a separate item.
    func test_optionHint_isItsLinesJoined() throws {
        let layout = UltraChoiceLayout.make(offer: offer(needsUnlock: true), selection: nil, device: .iPhone)
        let keepOption = try XCTUnwrap(layout.options.first)
        XCTAssertEqual(keepOption.hint, keepOption.lines.joined(separator: " "))
        XCTAssertTrue(keepOption.hint.hasSuffix(text(UltraChoiceCopy.needsUnlock(host: Self.host))), "the warning is read with Keep")
        let plain = try XCTUnwrap(UltraChoiceLayout.make(offer: offer(), selection: nil, device: .iPhone).options.first)
        XCTAssertEqual(plain.hint, text(UltraChoiceCopy.keepDetail))
    }

    func test_continueButton_table() {
        let rows: [(isWorking: Bool, hasError: Bool, retries: Bool, selection: UltraChoice, expected: UltraChoiceLayout.ContinueButton)] = [
            (false, false, true, .keep, .ready),
            (false, false, true, .move, .ready),
            (false, true, true, .move, .tryAgain),
            (false, true, true, .keep, .tryAgain),
            // An error no new try can mend (the session is not the account's, with the mode absent) never offers Try Again.
            (false, true, false, .move, .ready),
            (false, false, false, .move, .ready),
            // Copying is said only while a move runs: a Keep is one check with the server and copies nothing.
            (true, false, true, .move, .working(copying: true)),
            (true, false, true, .keep, .working(copying: false)),
            (true, true, true, .move, .working(copying: true)),
            (true, true, false, .move, .working(copying: true)),
        ]
        for row in rows {
            XCTAssertEqual(UltraChoiceLayout.continueButton(isWorking: row.isWorking, hasError: row.hasError, retries: row.retries,
                                                            selection: row.selection),
                           row.expected, "working \(row.isWorking), error \(row.hasError), retries \(row.retries), \(row.selection)")
        }
    }

    /// The Keep acknowledges the Sync Unlock warning only when the screen confirmed on showed it and Keep was the pick. Hard-coding
    /// either answer turns a row red.
    func test_acknowledgesSyncUnlock_table() {
        let warned = UltraChoiceLayout.make(offer: offer(needsUnlock: true), selection: .keep, device: .iPhone)
        let plain = UltraChoiceLayout.make(offer: offer(), selection: .keep, device: .iPhone)
        let moveBesideTheWarning = UltraChoiceLayout.make(offer: offer(needsUnlock: true), selection: .move, device: .iPhone)
        let rows: [(name: String, drawn: UltraChoiceLayout, expected: Bool)] = [
            ("Keep, with the warning on the screen", warned, true),
            ("Keep, with no warning", plain, false),
            ("Move selected while Keep shows the warning", moveBesideTheWarning, false),
            ("nothing drawn", UltraChoiceLayout(options: [], selection: .keep), false),
        ]
        XCTAssertTrue(warned.options.contains { $0.showsUnlock }, "precondition")
        for row in rows {
            XCTAssertEqual(UltraModeSheetModel.acknowledgesSyncUnlock(row.drawn), row.expected, row.name)
        }
    }

    /// What a failed call shows under the options. A busy coordinator or a choice no longer offered is not the listener's error and
    /// is never the move-failed sentence; the session's own message says what to do.
    func test_screenLine_table() {
        typealias Failure = UltraModeCoordinator.Failure
        let moveFailed = text(UltraChoiceCopy.moveFailed)
        let rows: [(failure: Failure, expected: String?)] = [
            (.busy, nil),
            (.notNeeded, nil),
            (.signInAgain, text(UltraChoiceCopy.signInAgain)),
            (.wrongPassword, text(UltraChoiceCopy.wrongPassword)),
            (.upload(.uploadFailed("x")), moveFailed),
            (.stopped, moveFailed),
            (.syncLocked, moveFailed),
            (.profileNotFound, moveFailed),
            (.needsSyncUnlockAcknowledged, moveFailed),
            (.refused(.activeSyncIsOnTheSameServer), moveFailed),
        ]
        for row in rows {
            XCTAssertEqual(UltraModeSheetModel.screenLine(for: row.failure), row.expected, "\(row.failure)")
        }
    }

    // MARK: - The sheet's model

    private func model(_ rig: CoordinatorRig, initialSelection: UltraChoice? = nil) -> UltraModeSheetModel {
        UltraModeSheetModel(coordinator: rig.coordinator, profileID: rig.yourPods.id, initialSelection: initialSelection)
    }

    private static let library = ["https://feeds.example.com/one.xml", "https://feeds.example.com/two.xml"]

    /// The layout the screen draws for the model's state now: what a tap on Continue hands the model.
    private func drawnLayout(_ model: UltraModeSheetModel) -> UltraChoiceLayout {
        guard let offer = model.screenOffer else { return UltraChoiceLayout(options: [], selection: .keep) }
        return UltraChoiceLayout.make(offer: offer, selection: model.selection, device: SyncChoiceDevice.current,
                                      modeInEffect: model.screenModeInEffect)
    }

    /// A tap on Continue on the screen as it is drawn now.
    private func tap(_ model: UltraModeSheetModel) async {
        await model.continueTapped(drawn: drawnLayout(model))
    }

    /// The gPodder listener's world for a move: a library, a purchased Sync Unlock, and its proof held.
    private func readyToMove(_ rig: CoordinatorRig, from role: CoordinatorRig.Role = .gPodder) throws {
        try rig.setLibrary(Self.library, of: rig.profile(role).id)
        rig.purchaseSyncUnlock()
        rig.appStore.state.withLock { $0.current = [.syncUnlock()] }
    }

    func test_theSheet_recomputesItsOffer_whenSyncUnlockIsBought() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        let model = model(rig)
        XCTAssertEqual(model.offer?.keepNeedsSyncUnlock, true, "precondition: keeping would lock the gPodder sync")

        // The view reads `offer` in its body: a purchase must invalidate that read, or the warning stays up after Sync Unlock is bought.
        let invalidated = expectation(description: "the offer's read is invalidated")
        withObservationTracking({ _ = model.offer }, onChange: { invalidated.fulfill() })
        rig.purchaseSyncUnlock()
        await fulfillment(of: [invalidated], timeout: 5)

        XCTAssertEqual(model.offer?.keepNeedsSyncUnlock, false, "state (b) is state (a) once Sync Unlock is bought, with no second offer")
        XCTAssertEqual(model.offer?.keepAllowed, true)
    }

    func test_theSheet_recomputesItsOffer_whenTheCoordinatorIsToldTheAccountChanged() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let model = model(rig)
        let invalidated = expectation(description: "the offer's read is invalidated")
        withObservationTracking({ _ = model.offer }, onChange: { invalidated.fulfill() })
        rig.coordinator.noteChanged()
        await fulfillment(of: [invalidated], timeout: 5)
    }

    func test_theModel_startsOnTheOffersPreselection_orTheOneItWasGiven() throws {
        let rows: [(name: String, active: CoordinatorRig.Role, saved: [CoordinatorRig.Role], initial: UltraChoice?, expected: UltraChoice)] = [
            ("a server preselects Keep", .gPodder, [.gPodder, .yourPods], nil, .keep),
            ("Vault preselects Move", .vault, [.vault, .yourPods], nil, .move),
            ("a given Move wins on a server", .gPodder, [.gPodder, .yourPods], .move, .move),
            ("a given Keep wins on Vault", .vault, [.vault, .yourPods], .keep, .keep),
        ]
        for row in rows {
            let rig = try CoordinatorRig(test: self, active: row.active, saved: row.saved)
            XCTAssertEqual(model(rig, initialSelection: row.initial).selection, row.expected, row.name)
        }
    }

    func test_modeInEffect_isTrueOnlyWhileTheModeNamesThisProfile() throws {
        for modeSet in [false, true] {
            let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: modeSet)
            XCTAssertEqual(model(rig).modeInEffect, modeSet, "mode set: \(modeSet)")
        }
    }

    // MARK: Keep

    func test_continue_withKeepSelected_setsTheMode_andClosesTheSheet() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let model = model(rig)
        XCTAssertEqual(model.selection, .keep)

        await tap(model)

        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
        XCTAssertTrue(model.isFinished)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.movedFromHost, "a Keep moves nothing, so no notice")
        XCTAssertEqual(rig.syncRuns, 0)
        XCTAssertFalse(model.isWorking)
    }

    /// The warning is on the screen the listener confirms on, so the confirmation carries it: without the acknowledgement the
    /// coordinator would refuse this Keep (`UltraModeCoordinatorTests.test_keep_thatWouldLockTheSync_isRefusedUntilAcknowledged`).
    func test_continue_withKeepAndTheWarningShown_acknowledgesTheWarning() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.accountVerdictUnlocked()
        let model = model(rig)
        XCTAssertEqual(model.offer?.keepNeedsSyncUnlock, true, "precondition: the warning is on the screen")

        await tap(model)

        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the Keep went through, so it was acknowledged")
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isFinished)
    }

    func test_continue_withNothingOffered_closesTheSheet_andChangesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: nil, saved: [.gPodder, .yourPods])
        let model = model(rig)
        XCTAssertNil(model.offer, "precondition: no active profile, so there is no choice")
        XCTAssertTrue(model.shouldClose, "the sheet has nothing to show")

        await tap(model)

        XCTAssertTrue(model.isFinished)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
    }

    // MARK: Move

    func test_continue_withMoveSelected_fromAServer_showsTheMovedNotice_namingTheServerItLeft() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        let model = model(rig, initialSelection: .move)

        await tap(model)

        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id, "the library moved and YourPods is the sync")
        XCTAssertNil(rig.settings.ultraOnlyProfileID)
        XCTAssertEqual(model.movedFromHost, CoordinatorWireProtocol.ownHost,
                       "the host was read before the move: after it the active profile is YourPods")
        XCTAssertFalse(model.isFinished, "the notice is on screen, and the listener closes it")
        XCTAssertFalse(model.shouldClose)
        XCTAssertNil(model.errorMessage)
    }

    func test_continue_withMoveSelected_fromVault_closesTheSheet_withNoHostNotice() async throws {
        let rig = try CoordinatorRig(test: self, active: .vault, saved: [.vault, .yourPods])
        try readyToMove(rig, from: .vault)
        let model = model(rig)
        XCTAssertEqual(model.selection, .move, "precondition: Vault preselects Move")

        await tap(model)

        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertNil(model.movedFromHost, "Vault has no server to say this app no longer updates")
        XCTAssertTrue(model.isFinished)
        XCTAssertNil(model.errorMessage)
    }

    /// The move switches the profile before it ends: from then on the live offer is gone (YourPods is the active profile), while the
    /// session settles and the first sync runs. The screen keeps drawing from the offer it was confirmed on, and nothing closes it.
    func test_whileTheMoveIsStillRunningAfterItsSwitch_theScreenKeepsTheOfferItWasConfirmedOn() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        let model = model(rig, initialSelection: .move)
        let confirmedOn = model.offer
        XCTAssertNotNil(confirmedOn)

        var seen: [(live: UltraChoiceOffer?, screen: UltraChoiceOffer?, working: Bool, shouldClose: Bool)] = []
        rig.runSync = { seen.append((model.offer, model.screenOffer, model.isWorking, model.shouldClose)) }
        await tap(model)

        XCTAssertEqual(seen.count, 1, "the move's first sync ran once")
        XCTAssertNil(seen.first?.live, "after the switch YourPods is the active profile, so no choice is offered")
        XCTAssertEqual(seen.first?.screen, confirmedOn, "the screen still has its offer")
        XCTAssertEqual(seen.first?.working, true)
        XCTAssertEqual(seen.first?.shouldClose, false, "the sheet is not closed from under a running move")
    }

    func test_continue_whenTheMoveFails_showsTheMoveFailedLine_changesNothing_andTheNextTryClearsIt() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        CoordinatorWireProtocol.reset(addStatus: 500)
        let model = model(rig, initialSelection: .move)

        await tap(model)

        XCTAssertEqual(model.errorMessage, text(UltraChoiceCopy.moveFailed))
        XCTAssertFalse(model.isFinished)
        XCTAssertNil(model.movedFromHost)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing switched")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the mode is as it was")
        XCTAssertNotNil(model.offer, "the screen is still the choice")

        CoordinatorWireProtocol.reset()
        await tap(model)

        XCTAssertNil(model.errorMessage, "a new try clears the line")
        XCTAssertEqual(model.movedFromHost, CoordinatorWireProtocol.ownHost)
    }

    /// With the mode in effect the sheet can sign the account in itself: the move's refusal opens the form in place of the
    /// choice, with no error line and no Try Again. A sign-in goes back to the choice with Move still picked, and moves nothing.
    func test_continue_whenTheSessionIsNotThisAccounts_withTheModeInEffect_showsTheSignInForm_thenTheChoiceAgain() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        rig.signedIn = nil
        rig.auth.onSignedIn = { [unowned rig] email in rig.signedIn = email }
        let model = model(rig, initialSelection: .move)

        await tap(model)

        let form = try XCTUnwrap(model.signInForm, "the form replaces the choice")
        XCTAssertNil(model.errorMessage, "no error line under the options")
        XCTAssertNil(model.screenErrorMessage)
        XCTAssertFalse(model.isFinished)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing moved")

        form.password = "right-password"
        await form.submit()

        XCTAssertNil(model.signInForm, "back to the choice")
        XCTAssertEqual(model.selection, .move, "with Move still picked")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "and no automatic move")
        XCTAssertEqual(CoordinatorWireProtocol.ours, ["POST /auth/session"], "only the sign-in's session check went out")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the mode is untouched")
        XCTAssertFalse(model.isFinished)
        XCTAssertFalse(model.shouldClose)
    }

    /// With the mode absent, the account is signed in from its profile in Manage Profiles: the sheet says so, Continue waits for
    /// Move (no Try Again, which would fail the same way), and Keep stays available.
    func test_continue_whenTheSessionIsNotThisAccounts_withTheModeAbsent_saysSo_andContinueWaitsForMove() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        try readyToMove(rig)
        rig.signedIn = nil
        let model = model(rig, initialSelection: .move)

        await tap(model)

        XCTAssertNil(model.signInForm, "no form: the coordinator signs the account in again only while the mode is in effect")
        XCTAssertEqual(model.screenErrorMessage, text(UltraChoiceCopy.signInAgain))
        XCTAssertTrue(model.continueBlocked)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)

        model.select(.keep)
        XCTAssertFalse(model.continueBlocked, "Keep needs no sign-in")
        XCTAssertNil(model.screenErrorMessage, "the line was about Move")
        model.select(.move)
        XCTAssertTrue(model.continueBlocked, "back on Move, it still waits")
        XCTAssertEqual(model.screenErrorMessage, text(UltraChoiceCopy.signInAgain))
    }

    /// A second tap while a call runs is the coordinator's `.busy`: it is not an error the listener caused, so it shows nothing.
    func test_continue_whileTheCoordinatorIsBusy_isIgnored_andShowsNoError() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        let entered = expectation(description: "the first move's upload is on the wire")
        CoordinatorWireProtocol.hold(path: "/api/yourpods/subscriptions/add", entered: entered)
        let model = model(rig, initialSelection: .move)
        let profileID = rig.yourPods.id
        let coordinator = rig.coordinator!
        let first = Task { try? await coordinator.moveLibrary(profileID: profileID) }
        await fulfillment(of: [entered], timeout: 10)
        XCTAssertTrue(model.isWorking, "precondition: the coordinator is working")

        await tap(model)

        XCTAssertNil(model.errorMessage, "busy is not the listener's error")
        XCTAssertFalse(model.isFinished)
        XCTAssertNil(model.movedFromHost)
        CoordinatorWireProtocol.release()
        await first.value
    }

    // MARK: Acting on what was drawn

    /// The tap starts a `Task`, so the model reads the world at least one hop after the tap. What it acts on is what the listener saw:
    /// a warning that was never on the screen was never acknowledged, whatever the world says by then.
    func test_continue_whenTheWarningAppearedAfterTheScreenWasDrawn_doesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let model = model(rig)
        let drawn = drawnLayout(model)
        XCTAssertFalse(drawn.options.contains { $0.showsUnlock }, "precondition: no warning was drawn")

        rig.entitlements.record(.syncUnlock(revoked: true))
        XCTAssertEqual(model.offer?.keepNeedsSyncUnlock, true, "precondition: keeping would now lock the sync")
        await model.continueTapped(drawn: drawn)

        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the Keep was not acknowledged, so it was not made")
        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
        XCTAssertFalse(model.isFinished)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isWorking)
    }

    /// A confirmed Keep must never become a move: the layout falls back to Move when Keep is no longer offered, and a move uploads the
    /// library, which the listener did not choose.
    func test_continue_whenKeepIsNoLongerOffered_doesNotMoveTheLibrary() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        try readyToMove(rig)
        let model = model(rig)
        let drawn = drawnLayout(model)
        XCTAssertEqual(drawn.selection, .keep, "precondition: Keep is what was drawn and confirmed")

        rig.settings.ultraOnlyProfileID = rig.yourPods.id   // the mode comes into effect: only Move is offered now
        XCTAssertTrue(model.modeInEffect, "precondition")
        await model.continueTapped(drawn: drawn)

        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing was uploaded")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing switched")
        XCTAssertNil(model.movedFromHost)
        XCTAssertFalse(model.isFinished)
        XCTAssertNil(model.errorMessage)
    }

    // MARK: Nothing runs after the sheet has finished

    /// `keep` does not suspend when the account is signed out, so a second tap cannot count on the first still running. Without the
    /// guard it would run `moveLibrary` after the Keep, and show its sign-in message.
    func test_aSecondTap_afterAKeepThatNeverSuspended_runsNothing_andShowsNoError() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        rig.signedIn = nil
        let model = model(rig)
        let drawn = drawnLayout(model)

        await model.continueTapped(drawn: drawn)
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "precondition: the Keep was made")
        XCTAssertTrue(model.isFinished)
        await model.continueTapped(drawn: drawn)

        XCTAssertNil(model.errorMessage, "the second tap ran nothing")
        XCTAssertNil(model.movedFromHost)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "no move")
        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
        XCTAssertTrue(model.shouldClose, "and the sheet is still closing")
    }

    /// The second tap carries the layout the live world draws after the Keep (only Move, the mode being in effect), so the screen
    /// check passes and only `!isFinished` stops a move of the library the listener never chose.
    func test_aSecondTap_afterAKeep_withTheLiveMoveOnlyLayout_runsNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        rig.signedIn = nil
        let model = model(rig)
        await tap(model)
        XCTAssertTrue(model.isFinished, "precondition: the Keep was made")
        let live = try XCTUnwrap(model.offer)
        let moveOnly = UltraChoiceLayout.make(offer: live, selection: .move, device: SyncChoiceDevice.current, modeInEffect: true)
        XCTAssertTrue(model.modeInEffect, "precondition: the live world offers only Move")
        XCTAssertEqual(moveOnly.options.map(\.choice), [.move])

        await model.continueTapped(drawn: moveOnly)

        XCTAssertNil(model.signInForm)
        XCTAssertNil(model.screenErrorMessage)
        XCTAssertNil(model.movedFromHost)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "no move")
        XCTAssertEqual(CoordinatorWireProtocol.requests, [], "nothing sent")
    }

    /// A tap on a screen the world has moved past does nothing, and the screen redraws, so the listener never faces a Continue that
    /// does nothing however often it is pressed.
    func test_aTapOnAScreenTheWorldMovedPast_redrawsTheScreen() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let model = model(rig)
        let drawn = drawnLayout(model)
        rig.entitlements.record(.syncUnlock(revoked: true))
        XCTAssertNotEqual(drawnLayout(model), drawn, "precondition: the screen would draw the warning now")

        let redrawn = expectation(description: "the screen's read is invalidated by the tap")
        withObservationTracking({ _ = model.screenOffer }, onChange: { redrawn.fulfill() })
        await model.continueTapped(drawn: drawn)
        await fulfillment(of: [redrawn], timeout: 2)

        XCTAssertNil(rig.settings.ultraOnlyProfileID, "and nothing was done")
    }

    /// "Copying your library…" is said only once the move is past its refusals: never for a move refused at once.
    func test_aMoveRefusedAtOnce_announcesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        rig.signedIn = nil
        let model = model(rig, initialSelection: .move)
        var announced: [String] = []
        model.announce = { announced.append($0) }

        await tap(model)
        await Task.yield()

        XCTAssertNotNil(model.signInForm, "precondition: the move was refused")
        XCTAssertEqual(announced, [])
    }

    func test_aMoveOnTheWire_announcesCopyingOnce() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        let entered = expectation(description: "the move's upload is on the wire")
        CoordinatorWireProtocol.hold(path: "/api/yourpods/subscriptions/add", entered: entered)
        let model = model(rig, initialSelection: .move)
        let said = expectation(description: "copying is announced")
        var announced: [String] = []
        model.announce = { announced.append($0); said.fulfill() }
        let drawn = drawnLayout(model)

        let move = Task { await model.continueTapped(drawn: drawn) }
        await fulfillment(of: [entered, said], timeout: 10)
        CoordinatorWireProtocol.release()
        await move.value

        XCTAssertEqual(announced, [text(UltraChoiceCopy.working)])
        XCTAssertEqual(model.movedFromHost, CoordinatorWireProtocol.ownHost)
    }

    func test_aSecondTap_afterAServerMove_leavesTheNoticeAlone() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        let model = model(rig, initialSelection: .move)
        let drawn = drawnLayout(model)

        await model.continueTapped(drawn: drawn)
        XCTAssertEqual(model.movedFromHost, CoordinatorWireProtocol.ownHost, "precondition: the notice is up")
        let requests = CoordinatorWireProtocol.requests
        await model.continueTapped(drawn: drawn)

        XCTAssertEqual(model.movedFromHost, CoordinatorWireProtocol.ownHost, "the notice stays")
        XCTAssertFalse(model.isFinished, "and the sheet is not closed from under it")
        XCTAssertFalse(model.shouldClose)
        XCTAssertEqual(CoordinatorWireProtocol.requests, requests, "nothing more was sent")
    }

    /// The Keep has been made, so the mode is in effect and a redraw from the live world would show only Move for a frame before the
    /// sheet closes. The screen keeps drawing what was confirmed.
    func test_afterAKeepFinishes_theScreenKeepsDrawingWhatWasConfirmed() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        rig.purchaseSyncUnlock()
        let model = model(rig)
        let confirmed = model.offer
        XCTAssertNotNil(confirmed)

        await tap(model)

        XCTAssertTrue(model.isFinished)
        XCTAssertTrue(model.modeInEffect, "precondition: live, the mode is in effect now")
        XCTAssertEqual(model.screenOffer, confirmed)
        XCTAssertFalse(model.screenModeInEffect, "the screen still draws both options")
    }

    // MARK: Closing, and the selection

    func test_shouldClose_whenNothingIsOffered_isTrueFromCreation_andStaysTrue() async throws {
        let rig = try CoordinatorRig(test: self, active: nil, saved: [.gPodder, .yourPods])
        let model = model(rig)
        XCTAssertTrue(model.shouldClose, "the sheet has nothing to show from the start")
        await model.continueTapped(drawn: UltraChoiceLayout(options: [], selection: .keep))
        XCTAssertTrue(model.shouldClose, "it does not flip back")
        XCTAssertTrue(model.isFinished)
    }

    func test_changingTheSelection_clearsTheErrorLine() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        try readyToMove(rig)
        CoordinatorWireProtocol.reset(addStatus: 500)
        let model = model(rig, initialSelection: .move)
        await tap(model)
        XCTAssertNotNil(model.errorMessage, "precondition: the move failed")

        model.select(.keep)

        XCTAssertNil(model.errorMessage, "the line was about the other option")
        XCTAssertEqual(model.selection, .keep)
    }

    // MARK: - Source rules

    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/\(relativePath)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The source with whole-line and trailing comments gone.
    private func code(_ source: String) -> String {
        source.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { return nil }
            return line.range(of: " // ").map { String(line[..<$0.lowerBound]) } ?? line
        }.joined(separator: "\n")
    }

    /// Every string literal in `code`, other than the names of SF Symbols.
    private func listenerLiterals(in code: String) throws -> [String] {
        var text = code
        for label in ["systemName", "systemImage"] {
            // The whole argument up to its comma or parenthesis, so a ternary of two symbol names goes too.
            text = text.replacingOccurrences(of: "\(label): [^),]*", with: "", options: .regularExpression)
        }
        let literal = try NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
        return literal.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// The only literals the screen file may hold: keys the app already translates (`Try Again`, `Done`, and the sheet's `Not Now`; the same
    /// words as every other screen's), and the one space the hint is joined with. Everything else a listener reads comes from `UltraChoiceCopy` or the layout.
    private static let reusedKeys: Set<String> = ["Try Again", "Done", "Not Now"]

    func test_theScreens_useTheCopyAndTheSharedPieces() throws {
        let screen = try source("Views/Ultra/UltraChoiceScreen.swift")
        let literals = try listenerLiterals(in: code(screen))
        XCTAssertEqual(literals.filter { !Self.reusedKeys.contains($0) && $0 != " " }, [],
                       "UltraChoiceScreen.swift shows a listener only UltraChoiceCopy and layout values")
        XCTAssertGreaterThan(code(screen).components(separatedBy: "UltraChoiceCopy.").count, 8, "the scan sees the copy members it is guarding")
        XCTAssertTrue(screen.contains("SyncSetupErrorLine("), "errors go through the shared line, which announces them")
        let traits = code(screen).components(separatedBy: "\n").filter { $0.contains(".accessibilityAddTraits(") }
        XCTAssertTrue(traits.contains { $0.contains(".isSelected") }, "the selected option carries .isSelected")
        XCTAssertFalse(code(screen).contains("#if os(iOS)"), "the file compiles into the Mac app")

        let sheet = try source("Views/Ultra/UltraModeSheet.swift")
        XCTAssertFalse(code(sheet).contains("#if os(iOS)"), "the file compiles into the Mac app")
        XCTAssertTrue(sheet.contains(".syncUnlockSheet(isPresented:"), "Get Sync Unlock opens the one unlock sheet")
        XCTAssertTrue(code(sheet).contains("playerManager.ultraMode"), "the sheet reaches the coordinator through PlayerManager")
        XCTAssertTrue(sheet.contains(".interactiveDismissDisabled("), "a swipe cannot take the sheet away from a running move")
        XCTAssertTrue(code(sheet).contains("minWidth: 480, minHeight: 560"), "the Mac sheet is as large as the app's other account sheets")
    }

    /// What the review of the first version found in the source, pinned where a unit test cannot reach it.
    func test_theSheetAndScreen_keepTheFixedStructure() throws {
        let screen = code(try source("Views/Ultra/UltraChoiceScreen.swift"))
        let sheet = code(try source("Views/Ultra/UltraModeSheet.swift"))
        let preview = code(try source("Views/Ultra/UltraChoicePreview.swift"))

        // A Button is already one element for VoiceOver: the explicit label, value, hint and traits sit on it, as on `SyncChoiceButton`.
        XCTAssertFalse(screen.contains(".accessibilityElement(children: .ignore)"))
        // Touch targets and Dynamic Type.
        XCTAssertTrue(screen.contains("minHeight: 44"), "'What this means' is a 44 pt target")
        XCTAssertTrue(screen.contains("@ScaledMetric"), "the moved notice's symbol scales with the text")
        // `onClose` has one door, so it fires at most once per presentation, however the sheet is asked to go.
        XCTAssertEqual(sheet.components(separatedBy: "onClose()").count - 1, 1, "onClose() is called in one place only")
        XCTAssertTrue(sheet.contains("guard !didClose"), "and that place remembers that it has been called, and refuses a second")
        // Every literal the close button is given is a key the app already translates.
        let screenAndSheet = [screen, sheet, preview].joined(separator: "\n")
        let closeTitles = try NSRegularExpression(pattern: #"ultraCloseButton\("([^"]*)""#)
            .matches(in: screenAndSheet, range: NSRange(screenAndSheet.startIndex..., in: screenAndSheet))
            .compactMap { Range($0.range(at: 1), in: screenAndSheet).map { String(screenAndSheet[$0]) } }
        XCTAssertFalse(closeTitles.isEmpty, "the scan sees the close buttons")
        XCTAssertEqual(closeTitles.filter { !Self.reusedKeys.contains($0) }, [])
        // The preview draws what the real sheet does: no close button over the moved notice, and a disabled one while working.
        XCTAssertTrue(preview.contains("isDisabled: scenario == .working"))
        // The sign-in form replaces the choice under the same close button, in the sheet and in the preview.
        XCTAssertTrue(preview.contains("UltraSignInAgainForm("), "the preview draws the sign-in form (`signIn`)")
        XCTAssertTrue(sheet.contains("UltraSignInAgainForm("), "the sheet draws the inline sign-in form")
        XCTAssertTrue(sheet.contains("continueBlocked: model.continueBlocked"), "the screen is told when Continue waits")
        XCTAssertTrue(sheet.contains("errorMessage: model.screenErrorMessage"), "the screen shows the sheet's line")
        let closeButton = try XCTUnwrap(preview.range(of: ".ultraCloseButton(")?.lowerBound)
        let notice = try XCTUnwrap(preview.range(of: "UltraMovedNotice(host:")?.lowerBound)
        XCTAssertEqual(preview.components(separatedBy: ".ultraCloseButton(").count - 1, 1)
        XCTAssertLessThan(closeButton, notice, "the close button belongs to the choice, which comes before the notice in the file")
    }

    /// The two words the screen file reuses are real catalog keys with all five translations, or the scan above would bless a literal that ships English.
    func test_theReusedKeys_areTranslatedInTheCatalog() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        for key in Self.reusedKeys {
            let localizations = (strings[key]?["localizations"] as? [String: Any]) ?? [:]
            XCTAssertEqual(Set(localizations.keys), ["de", "es", "fr", "it", "nl"], "\(key) is translated in all five languages")
        }
    }

    // MARK: - The DEBUG preview

    func test_theChoicePreview_readsItsScenario_andCannedOffersMatchTheStates() throws {
        let rows: [(arguments: [String], expected: UltraChoicePreview.Scenario?)] = [
            ([], nil),
            (["-ultraChoicePreview", "keep"], .keep),
            (["x", "-ultraChoicePreview", "locked", "-y"], .locked),
            (["-ultraChoicePreview", "vault"], .vault),
            (["-ultraChoicePreview", "onlyMove"], .onlyMove),
            (["-ultraChoicePreview", "working"], .working),
            (["-ultraChoicePreview", "failed"], .failed),
            (["-ultraChoicePreview", "moved"], .moved),
            (["-ultraChoicePreview", "signIn"], .signIn),
            (["-ultraChoicePreview", "nope"], nil),
            (["-ultraChoicePreview"], nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraChoicePreview.scenario(in: row.arguments), row.expected, "\(row.arguments)")
        }
        XCTAssertEqual(UltraChoicePreview.Scenario.allCases.count, 8)
        let signIn = try XCTUnwrap(UltraChoicePreview.offer(for: .signIn), "the sign-in form sits where the choice is, so it has an offer")
        XCTAssertEqual(signIn.currentSync, .server(host: UltraChoicePreview.host))
        let keepOffer = try XCTUnwrap(UltraChoicePreview.offer(for: .keep))
        XCTAssertTrue(keepOffer.keepAllowed && !keepOffer.keepNeedsSyncUnlock && keepOffer.preselected == .keep)
        let locked = try XCTUnwrap(UltraChoicePreview.offer(for: .locked))
        XCTAssertTrue(locked.keepAllowed && locked.keepNeedsSyncUnlock)
        let vault = try XCTUnwrap(UltraChoicePreview.offer(for: .vault))
        XCTAssertEqual(vault.currentSync, .vault)
        XCTAssertEqual(vault.preselected, .move)
        let onlyMove = try XCTUnwrap(UltraChoicePreview.offer(for: .onlyMove))
        XCTAssertFalse(onlyMove.keepAllowed)
        XCTAssertNil(UltraChoicePreview.offer(for: .moved), "the moved notice has no offer")
    }
}
