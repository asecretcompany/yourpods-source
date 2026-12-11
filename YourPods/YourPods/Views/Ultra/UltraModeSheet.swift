import os
import SwiftUI

/// What `UltraModeSheet` shows and does: the offer for one saved YourPods profile, the listener's pick, and Continue.
/// It holds no storage of its own: every answer comes from the coordinator each time it is read, so the sheet follows the world.
///
/// `offer` reads the coordinator's `revision` (the app bumps it when the mode or the account changes) and the Sync Unlock records
/// (`EntitlementStore.records`, which `status(assumingUltraOnly:)` reads), both `@Observable`. A purchase of Sync Unlock made from the
/// sheet therefore turns "keep needs the unlock" into "keep is free" in the same screen, with no second offer.
@MainActor @Observable
final class UltraModeSheetModel {
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// What the screen is drawn from while a call runs: the offer and the mode as the listener confirmed on them.
    private struct Confirmed {
        let offer: UltraChoiceOffer
        let modeInEffect: Bool
    }

    private let coordinator: UltraModeCoordinator
    private let profileID: String
    /// The listener's pick. `UltraChoiceLayout` decides which option that draws as selected. Changed only by `select(_:)`.
    private(set) var selection: UltraChoice
    /// The line under the options after a call failed; cleared when the next one starts or the pick changes.
    private(set) var errorMessage: String?
    /// Set after a move from a server: the host this app no longer updates, read before the move (after it the active profile is YourPods).
    private(set) var movedFromHost: String?
    /// The call ended and the sheet has nothing more to show. Nothing runs after this.
    private(set) var isFinished = false
    private var isRunning = false
    private var confirmed: Confirmed?
    /// The sign-in form shown in place of the choice: a move found the account signed out while the mode was in effect, which
    /// the coordinator can mend. Gone once the account is signed in; the choice is back with Move still picked, and nothing moves.
    private(set) var signInForm: UltraSignInAgainModel?
    /// A move found the account signed out with the mode absent: only Manage Profiles signs it in, so Move waits.
    private var moveWaitsForSignIn = false
    /// Bumped when a tap found the screen out of date, so the screen redraws: a Continue that does nothing must not stay drawn.
    private var staleTaps = 0
    /// Speaks a VoiceOver announcement. Replaced in tests.
    @ObservationIgnored var announce: @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    /// - Parameter initialSelection: the option to start on, or nil for the offer's own preselection.
    init(coordinator: UltraModeCoordinator, profileID: String, initialSelection: UltraChoice? = nil) {
        self.coordinator = coordinator
        self.profileID = profileID
        selection = initialSelection ?? coordinator.offer(forSavedProfile: profileID)?.preselected ?? .keep
    }

    /// The choice on offer now, or nil when there is none: the profile is gone, nothing is active, or YourPods is the sync.
    var offer: UltraChoiceOffer? {
        _ = coordinator.revision
        return coordinator.offer(forSavedProfile: profileID)
    }

    /// Whether the listener is already keeping their sync with this account: then only "Move" is on offer.
    var modeInEffect: Bool {
        guard let email = offer?.email, case .ultraOnly(let modeEmail, _, _) = coordinator.settingsState else { return false }
        return EntitlementStore.isSameAccount(modeEmail, as: email)
    }

    /// A call is running: this sheet's own, or another screen's.
    var isWorking: Bool { isRunning || coordinator.isWorking }

    /// Continue waits: Move is picked and needs a sign-in this sheet cannot make.
    var continueBlocked: Bool { moveWaitsForSignIn && selection == .move }

    /// The line under the options: the last call's failure, or, while Continue waits for Move, what to do about it.
    var screenErrorMessage: String? {
        errorMessage ?? (continueBlocked ? String(localized: UltraChoiceCopy.signInAgain) : nil)
    }

    /// Whether the Keep the screen confirmed on acknowledges the Sync Unlock warning: only when Keep was the pick and the warning was on
    /// that screen. Read from what was drawn, never from the world after the tap.
    static func acknowledgesSyncUnlock(_ drawn: UltraChoiceLayout) -> Bool {
        drawn.selection == .keep && drawn.options.contains { $0.choice == .keep && $0.showsUnlock }
    }

    /// What a failed call shows under the options. A busy coordinator (another screen's call) and a choice no longer offered are
    /// not the listener's doing, so they show nothing, never the move-failed sentence that their `localizedDescription` reads as.
    static func screenLine(for failure: UltraModeCoordinator.Failure) -> String? {
        switch failure {
        case .busy, .notNeeded: nil
        case .signInAgain: String(localized: UltraChoiceCopy.signInAgain)
        case .wrongPassword: String(localized: UltraChoiceCopy.wrongPassword)
        case .stopped, .refused, .needsSyncUnlockAcknowledged, .upload, .profileNotFound, .syncLocked: String(localized: UltraChoiceCopy.moveFailed)
        }
    }

    /// What the screen draws. A move switches the profile before it ends, so the live offer is gone while the session settles and the
    /// first sync runs; a Keep sets the mode, so the live world already offers only Move while the sheet closes. From the tap until the
    /// sheet is gone, the screen keeps the offer it was confirmed on.
    var screenOffer: UltraChoiceOffer? {
        _ = staleTaps
        return holdsConfirmed ? (confirmed?.offer ?? offer) : offer
    }

    /// `modeInEffect` as the screen draws it: held with the offer, because a move clears the mode and a keep sets it.
    var screenModeInEffect: Bool { holdsConfirmed ? (confirmed?.modeInEffect ?? modeInEffect) : modeInEffect }

    /// The sheet is done: a call finished it, or no choice is left to show. Never while a call runs, and never over the moved notice.
    var shouldClose: Bool { isFinished || (!isRunning && movedFromHost == nil && screenOffer == nil) }

    private var holdsConfirmed: Bool { isRunning || isFinished }

    /// The listener picked an option. A failure line was about the other one, so it goes.
    func select(_ choice: UltraChoice) {
        selection = choice
        errorMessage = nil
    }

    /// Continue: "Keep" sets the mode, "Move" copies the library. What the listener sees afterwards is this model's state.
    ///
    /// - Parameter drawn: the layout the screen drew when the listener tapped. The tap starts a `Task`, so the world is read at least
    ///   one hop later, and it may have changed: a warning may have appeared, or Keep may no longer be offered (which the layout reads
    ///   as Move, and a move uploads the library). The model acts on `drawn`, and only when the layout it would draw now is the same;
    ///   otherwise it does nothing and the screen redraws.
    ///
    /// Nothing runs once the sheet is finished or a move's notice is up, even if the earlier call never suspended (a Keep with a
    /// signed-out account does not), and a second tap while one runs is ignored. Two failures never reach the listener as an error: a
    /// second tap that reaches the coordinator (`busy`), and a choice the coordinator no longer offers (`notNeeded`, which closes).
    func continueTapped(drawn: UltraChoiceLayout) async {
        guard !isRunning, !isFinished, movedFromHost == nil else {
            Self.logger.info("⟦ULTRA⟧ the mode sheet's Continue was ignored: a call is running or the sheet has finished")
            return
        }
        guard let live = offer else {
            Self.logger.info("⟦ULTRA⟧ the mode sheet has no choice to make: closing")
            isFinished = true
            return
        }
        let inEffect = modeInEffect
        let now = UltraChoiceLayout.make(offer: live, selection: selection, device: SyncChoiceDevice.current, modeInEffect: inEffect)
        guard now == drawn else {
            Self.logger.info("⟦ULTRA⟧ the mode sheet's screen changed before Continue was acted on: nothing was done, redrawing")
            staleTaps += 1
            return
        }
        isRunning = true
        confirmed = Confirmed(offer: live, modeInEffect: inEffect)
        errorMessage = nil
        defer {
            isRunning = false
            // A finished sheet keeps what it was confirmed on until it is gone.
            if !isFinished { confirmed = nil }
        }
        do throws(UltraModeCoordinator.Failure) {
            switch drawn.selection {
            case .keep:
                try await coordinator.keep(profileID: profileID, acknowledgedSyncUnlock: Self.acknowledgesSyncUnlock(drawn))
                isFinished = true
            case .move:
                // Read now: after the move the active profile is YourPods, and the server is gone from the offer.
                let host: String? = if case .server(let host) = live.currentSync { host } else { nil }
                // Only this sheet's own move says it is copying: not another screen's call, which also makes `isWorking` true. Said
                // once the move is past its refusals: every refusal comes before the move's first suspension, and this task runs
                // only then; a refusal cancels it first.
                let working = String(localized: UltraChoiceCopy.working)
                let announcement = Task { @MainActor [announce] in
                    guard !Task.isCancelled else { return }
                    announce(working)
                }
                defer { announcement.cancel() }
                try await coordinator.moveLibrary(profileID: profileID)
                if let host { movedFromHost = host } else { isFinished = true }
            }
        } catch {
            switch error {
            case .busy:
                Self.logger.info("⟦ULTRA⟧ the mode sheet's Continue was ignored: another Ultra change is running")
            case .notNeeded:
                Self.logger.info("⟦ULTRA⟧ the mode sheet's choice is no longer offered: closing")
                isFinished = true
            case .signInAgain where inEffect:
                // The coordinator signs the Ultra-only account in again, so the form takes the choice's place. No error line.
                Self.logger.info("⟦ULTRA⟧ the mode sheet's move needs a sign-in: showing the form")
                signInForm = UltraSignInAgainModel(coordinator: coordinator, onSignedIn: { [weak self] in self?.signInForm = nil })
            case .signInAgain:
                // With the mode absent the account is signed in from its profile; Move waits, and no Try Again is offered.
                Self.logger.info("⟦ULTRA⟧ the mode sheet's move needs a sign-in from Manage Profiles: Move waits")
                moveWaitsForSignIn = true
            case .stopped, .refused, .needsSyncUnlockAcknowledged, .wrongPassword, .upload, .profileNotFound, .syncLocked:
                Self.logger.info("⟦ULTRA⟧ the mode sheet's call failed: \(String(describing: error), privacy: .public)")
                errorMessage = Self.screenLine(for: error)
            }
        }
    }
}

/// The Ultra choice outside the setup flow, for a YourPods profile that is already saved: the plan card
/// and Settings present it. "Keep" sets Ultra-only mode for the profile; "Move" copies the library to YourPods and then, for a listener
/// who had a server, says that this app no longer updates it. Dismissing it changes nothing.
///
/// `onClose` is called at most once per presentation, whatever asks the sheet to go: Not Now, the moved notice's Done, or a choice that
/// is no longer there. It is not called when the listener swipes the sheet away, so a presenter cleans up through its own binding too.
///
/// Reads the coordinator through `PlayerManager.ultraMode` and the Sync Unlock store for its purchase sheet. A Mac sheet inherits no
/// environment, so **a presenter must inject `PlayerManager` and `EntitlementStore`** (`MacSheetEnvironmentSweepTests` checks it).
struct UltraModeSheet: View {
    let profileID: String
    let initialSelection: UltraChoice?
    let onClose: () -> Void

    @Environment(PlayerManager.self) private var playerManager
    @Environment(EntitlementStore.self) private var entitlements
    @State private var model: UltraModeSheetModel?
    @State private var showsSyncUnlock = false
    @State private var didClose = false

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    init(profileID: String, initialSelection: UltraChoice? = nil, onClose: @escaping () -> Void) {
        self.profileID = profileID
        self.initialSelection = initialSelection
        self.onClose = onClose
    }

    var body: some View {
        NavigationStack { content }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
        // A swipe must not take the sheet away from a running move.
        .interactiveDismissDisabled(model?.isWorking ?? false)
        .syncUnlockSheet(isPresented: $showsSyncUnlock, entitlements: entitlements) {}
        .onAppear { makeModelIfNeeded() }
        .onChange(of: model?.shouldClose ?? false) { _, shouldClose in
            if shouldClose { close() }
        }
    }

    @ViewBuilder private var content: some View {
        if let model {
            if let host = model.movedFromHost {
                UltraMovedNotice(host: host, onDone: close)
            } else if let offer = model.screenOffer {
                Group {
                    if let form = model.signInForm {
                        UltraSignInAgainForm(email: form.email ?? offer.email,
                                             password: Binding(get: { form.password }, set: { form.password = $0 }),
                                             errorMessage: form.errorMessage, isWorking: form.isWorking,
                                             onSubmit: { Task { await form.submit() } })
                    } else {
                        UltraChoiceScreen(offer: offer, selection: Binding(get: { model.selection }, set: { model.select($0) }),
                                          isWorking: model.isWorking,
                                          errorMessage: model.screenErrorMessage, modeInEffect: model.screenModeInEffect,
                                          continueBlocked: model.continueBlocked,
                                          onContinue: { drawn in Task { await model.continueTapped(drawn: drawn) } },
                                          onUnlockSync: { showsSyncUnlock = true })
                    }
                }
                // Dismissing changes nothing. Not while a call runs, and not over the moved notice, which has its own Done.
                .ultraCloseButton("Not Now", systemImage: "xmark", semantic: .cancel, isDisabled: model.isWorking) { close() }
            } else {
                Color.clear
            }
        } else {
            Color.clear
        }
    }

    /// The one place `onClose` is called, so it is called once.
    private func close() {
        guard !didClose else { return }
        didClose = true
        onClose()
    }

    private func makeModelIfNeeded() {
        guard model == nil else { return }
        guard let coordinator = playerManager.ultraMode else {
            // Not in a Mac test host, and never before the app has wired it: there is nothing to choose, so the sheet goes.
            Self.logger.info("⟦ULTRA⟧ the mode sheet found no coordinator: closing")
            close()
            return
        }
        // A sheet presented with nothing to choose has `shouldClose` from the start, and closes through `onChange` above.
        model = UltraModeSheetModel(coordinator: coordinator, profileID: profileID, initialSelection: initialSelection)
    }
}

// MARK: - "Use YourPods for Ultra only?"

/// One entry of the confirmation's "Sync with" picker: a saved gPodder or Nextcloud profile, a saved Vault profile, or this device as a
/// new Vault profile (only when none is saved).
struct UltraBackTarget: Equatable, Identifiable {
    enum Kind: Equatable { case server(host: String), thisDevice }
    let target: UltraModeCoordinator.SyncTarget
    /// The saved profile's name; nil for the new Vault entry, which is named by `UltraChoiceCopy.backThisDevice`.
    let name: String?
    let kind: Kind
    /// Beside an Ultra-only account this target syncs only with Sync Unlock (`UltraModeCoordinator.syncNeedsSyncUnlock`; Vault needs
    /// none).
    let needsSyncUnlock: Bool

    var id: String {
        switch target {
        case .profile(let id): id
        case .newVault: "newVault"
        }
    }
}

/// The confirmation's decisions. Pure, so they are tested without SwiftUI.
@MainActor
enum UltraUseForUltraOnlyPolicy {
    /// The profiles `useForUltraOnly(syncWith:acknowledgedSyncUnlock:)` accepts beside `ultra`, in the saved order: never a YourPods
    /// profile on a server (blank username or not), never a gPodder profile on the account's own server (`isExcluded`). A saved Vault
    /// profile is listed as itself; this device is offered as a new Vault only when none is saved, so no second Vault profile is made.
    static func targets(saved: [ServerProfile], ultra: ServerProfile) -> [UltraBackTarget] {
        var targets: [UltraBackTarget] = saved.compactMap { profile in
            guard profile.id != ultra.id, !(profile.profileType == .yourpodsPro && !profile.isLocal),
                  !UltraAccountResolver.isExcluded(active: profile, ultra: ultra) else { return nil }
            if profile.isLocal {
                return UltraBackTarget(target: .profile(id: profile.id), name: profile.name, kind: .thisDevice, needsSyncUnlock: false)
            }
            return UltraBackTarget(target: .profile(id: profile.id), name: profile.name,
                                   kind: .server(host: UltraAccountResolver.host(of: profile.baseUrl) ?? profile.name),
                                   needsSyncUnlock: UltraModeCoordinator.syncNeedsSyncUnlock(beside: profile))
        }
        if !saved.contains(where: \.isLocal) {
            targets.append(UltraBackTarget(target: .newVault, name: nil, kind: .thisDevice, needsSyncUnlock: false))
        }
        return targets
    }

    /// The Sync Unlock warning shows for a server target whose sync would be locked beside the Ultra-only account.
    static func showsWarning(_ target: UltraBackTarget, status: SyncAccessStatus) -> Bool {
        target.needsSyncUnlock && status == .locked
    }
}

/// What `UltraUseForUltraOnlySheet` shows and does: the targets, the listener's pick, and the one call. It reads the world
/// each time (the coordinator's `revision`, the Sync Unlock records), and holds what the listener confirmed on while the call runs.
@MainActor @Observable
final class UltraUseForUltraOnlyModel {
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private struct Confirmed {
        let targets: [UltraBackTarget]
        let selected: UltraBackTarget
        let warning: Bool
    }

    private let coordinator: UltraModeCoordinator
    private let entitlements: EntitlementStore
    @ObservationIgnored private let savedProfiles: @MainActor () -> [ServerProfile]
    private var selectionID: String?
    private var confirmed: Confirmed?
    private var isRunning = false
    /// Bumped when a tap found the screen out of date, so the screen redraws.
    private var staleTaps = 0
    /// The line under the picker after a call failed; cleared when the next one starts or the pick changes.
    private(set) var errorMessage: String?
    /// The call ended and the sheet has nothing more to show.
    private(set) var isFinished = false

    /// - Parameter savedProfiles: the saved profiles as the coordinator reads them (`ServerProfile.loadSaved()` in the app).
    init(coordinator: UltraModeCoordinator, entitlements: EntitlementStore, savedProfiles: @escaping @MainActor () -> [ServerProfile]) {
        self.coordinator = coordinator
        self.entitlements = entitlements
        self.savedProfiles = savedProfiles
    }

    /// The account, while YourPods is the active sync and the account may be used for Ultra only; nil otherwise.
    var email: String? {
        guard case .canUseForUltraOnly(let email, yourPodsIsActive: true) = coordinator.settingsState else { return nil }
        return email
    }

    /// The targets the coordinator accepts now, or none when there is nothing to confirm.
    var targets: [UltraBackTarget] {
        _ = staleTaps
        if let confirmed { return confirmed.targets }
        guard let email else { return [] }
        let saved = savedProfiles()
        guard let ultra = saved.first(where: { UltraAccountResolver.liveYourPodsEmail(of: $0) == email }) else { return [] }
        return UltraUseForUltraOnlyPolicy.targets(saved: saved, ultra: ultra)
    }

    /// The picked target: the listener's pick while it is still on offer, else the first.
    var selected: UltraBackTarget? {
        if let confirmed { return confirmed.selected }
        let targets = targets
        return targets.first { $0.id == selectionID } ?? targets.first
    }

    /// Whether the Sync Unlock warning is on the screen for the picked target.
    var showsWarning: Bool {
        if let confirmed { return confirmed.warning }
        guard let selected, let email else { return false }
        return UltraUseForUltraOnlyPolicy.showsWarning(selected, status: entitlements.status(assumingUltraOnly: email))
    }

    var isWorking: Bool { isRunning || coordinator.isWorking }

    /// The sheet is done: the call finished it, or nothing is left to confirm. Never while the call runs.
    var shouldClose: Bool { isFinished || (!isRunning && targets.isEmpty) }

    func select(_ id: String) {
        selectionID = id
        errorMessage = nil
    }

    /// What a failed call shows under the picker. A busy coordinator and a call no longer needed are not the listener's doing; a refused
    /// acknowledgement means the warning is on screen now (the status it reads is observed), which says it. Everything else: the
    /// choice screen's failure line (nothing was changed).
    static func screenLine(for failure: UltraModeCoordinator.Failure) -> String? {
        switch failure {
        case .busy, .notNeeded, .needsSyncUnlockAcknowledged: nil
        case .signInAgain, .wrongPassword, .stopped, .refused, .upload, .profileNotFound, .syncLocked:
            UltraModeSheetModel.screenLine(for: failure)
        }
    }

    /// Confirm, for the target and warning that were drawn when the listener tapped. The tap starts a `Task`, so the world is read again
    /// here: when the screen would now draw another target or another warning, nothing is done and the screen redraws. Sync Unlock is
    /// acknowledged exactly when the warning was drawn, so a purchase revoked while the switch waits is refused inside it.
    func confirm(drawn: UltraBackTarget, drawnWarning: Bool) async {
        guard !isRunning, !isFinished else {
            Self.logger.info("⟦ULTRA⟧ the Ultra-only confirmation was ignored: a call is running or the sheet has finished")
            return
        }
        guard selected == drawn, showsWarning == drawnWarning else {
            Self.logger.info("⟦ULTRA⟧ the Ultra-only confirmation's screen changed before it was acted on: nothing was done, redrawing")
            staleTaps += 1
            return
        }
        confirmed = Confirmed(targets: targets, selected: drawn, warning: drawnWarning)
        isRunning = true
        errorMessage = nil
        defer {
            isRunning = false
            if !isFinished { confirmed = nil }
        }
        do throws(UltraModeCoordinator.Failure) {
            try await coordinator.useForUltraOnly(syncWith: drawn.target,
                                                  acknowledgedSyncUnlock: drawnWarning)
            isFinished = true
        } catch {
            Self.logger.info("⟦ULTRA⟧ the Ultra-only confirmation's call failed: \(String(describing: error), privacy: .public)")
            errorMessage = Self.screenLine(for: error)
        }
    }
}

/// "Use YourPods for Ultra only?", from Settings while YourPods is the active sync: the sync to go back to ("Sync with":
/// another saved profile, by name and host, or this device), what that means for a server, the Sync Unlock warning where the target's
/// sync would be locked, then Use for Ultra Only and Cancel. Cancel, or a swipe, changes nothing.
///
/// Reads the coordinator through `PlayerManager.ultraMode` and the Sync Unlock store. A Mac sheet inherits no environment, so **a
/// presenter must inject `PlayerManager` and `EntitlementStore`** (`MacSheetEnvironmentSweepTests` checks it).
struct UltraUseForUltraOnlySheet: View {
    let onDone: () -> Void

    @Environment(PlayerManager.self) private var playerManager
    @Environment(EntitlementStore.self) private var entitlements
    @State private var model: UltraUseForUltraOnlyModel?
    @State private var showsSyncUnlock = false
    @State private var didFinish = false

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    init(onDone: @escaping () -> Void) {
        self.onDone = onDone
    }

    var body: some View {
        NavigationStack {
            if let model { form(model) } else { Color.clear }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 480)
        #endif
        .interactiveDismissDisabled(model?.isWorking ?? false)
        .syncUnlockSheet(isPresented: $showsSyncUnlock, entitlements: entitlements) {}
        .onAppear { makeModelIfNeeded() }
        .onChange(of: model?.shouldClose ?? false) { _, shouldClose in
            if shouldClose { finish() }
        }
    }

    private func form(_ model: UltraUseForUltraOnlyModel) -> some View {
        let selected = model.selected
        let warning = model.showsWarning
        let host = Self.host(of: selected)
        // The warning names the target's host; spoken once when it appears (below).
        let warningHost = warning ? host : nil
        let warningText = warningHost.map { String(localized: UltraChoiceCopy.needsUnlock(host: $0)) }
        return Form {
            Section {
                Text(UltraChoiceCopy.backTitle)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            Section {
                Picker(selection: Binding(get: { model.selected?.id ?? "" }, set: { model.select($0) })) {
                    ForEach(model.targets) { target in
                        targetLabel(target).tag(target.id)
                    }
                } label: {
                    Text(UltraChoiceCopy.backSyncWith)
                }
                .pickerStyle(.menu)
                .disabled(model.isWorking)
                if let host {
                    Text(UltraChoiceCopy.backBody(host: host))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let warningHost {
                Section {
                    Text(UltraChoiceCopy.needsUnlock(host: warningHost))
                        .fixedSize(horizontal: false, vertical: true)
                    Button { showsSyncUnlock = true } label: {
                        Text(UltraChoiceCopy.unlockSync)
                    }
                    .disabled(model.isWorking)
                }
            }
            if let errorMessage = model.errorMessage {
                Section { SyncSetupErrorLine(message: errorMessage) }
            }
            Section {
                confirmButton(model, selected: selected, host: host, warning: warning)
                Button(role: .cancel) { finish() } label: {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.isWorking)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
            }
        }
        // The warning appears, or names another server, when the target changes to one that needs it (or a purchase is revoked):
        // VoiceOver is told once each time. When it goes, the Sync Unlock sheet has just announced the unlock itself, and a second
        // message would cut that one off.
        .onChange(of: warningText) { old, new in
            if old != new, let new { AccessibilityNotification.Announcement(new).post() }
        }
    }

    /// The host of a server target; nil for this device.
    private static func host(of target: UltraBackTarget?) -> String? {
        guard case .server(let host)? = target?.kind else { return nil }
        return host
    }

    /// A target as the picker lists it: a server profile by its name and host, a saved Vault profile by its name, and this device.
    @ViewBuilder private func targetLabel(_ target: UltraBackTarget) -> some View {
        switch (target.kind, target.name) {
        case (.server(let host), let name):
            VStack(alignment: .leading) {
                Text(verbatim: name ?? host)
                Text(verbatim: host)
            }
        case (.thisDevice, let name?):
            Text(verbatim: name)
        case (.thisDevice, nil):
            Text(UltraChoiceCopy.backThisDevice(SyncChoiceDevice.current))
        }
    }

    /// Use for Ultra Only, acting on what is drawn now: the target and whether the warning is on screen. Its VoiceOver hint is the whole
    /// body for a server target; this device has no body, so no hint.
    @ViewBuilder private func confirmButton(_ model: UltraUseForUltraOnlyModel, selected: UltraBackTarget?, host: String?,
                                            warning: Bool) -> some View {
        let button = Button {
            guard let selected else { return }
            Task { await model.confirm(drawn: selected, drawnWarning: warning) }
        } label: {
            Group {
                if model.isWorking {
                    ProgressView()
                } else {
                    Text(UltraChoiceCopy.backConfirm)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(model.isWorking || selected == nil)
        // The spinner has no text: the button is still Use for Ultra Only.
        .accessibilityLabel(String(localized: UltraChoiceCopy.backConfirm))
        if let host {
            button.accessibilityHint(String(localized: UltraChoiceCopy.backBody(host: host)))
        } else {
            button
        }
    }

    /// The one place `onDone` is called, so it is called once.
    private func finish() {
        guard !didFinish else { return }
        didFinish = true
        onDone()
    }

    private func makeModelIfNeeded() {
        guard model == nil else { return }
        guard let coordinator = playerManager.ultraMode else {
            Self.logger.info("⟦ULTRA⟧ the Ultra-only confirmation found no coordinator: closing")
            finish()
            return
        }
        model = UltraUseForUltraOnlyModel(coordinator: coordinator, entitlements: entitlements, savedProfiles: { ServerProfile.loadSaved() })
    }
}

/// The sign-in-again form's model: the account's password, and the one call that signs the Ultra-only account in again,
/// the coordinator's "Sign in again to use Ultra". The coordinator does the signing in; this file names no other way to it. A failure is
/// shown by its case, never by its description (whose text turns a busy or stopped call into the move-failed sentence): a wrong
/// password says so, an account that is already signed in counts as done, and anything else says nothing and leaves the form up.
@MainActor @Observable
final class UltraSignInAgainModel {
    /// What a failed call means to the form.
    enum Outcome: Equatable { case signedIn, wrongPassword, nothing }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private let coordinator: UltraModeCoordinator
    @ObservationIgnored private let onSignedIn: @MainActor () -> Void
    var password = ""
    /// The line under the field after a wrong password; cleared when the next try starts.
    private(set) var errorMessage: String?
    private(set) var isWorking = false

    /// - Parameter onSignedIn: called once the account is signed in: the host goes back to what it showed before.
    init(coordinator: UltraModeCoordinator, onSignedIn: @escaping @MainActor () -> Void) {
        self.coordinator = coordinator
        self.onSignedIn = onSignedIn
    }

    /// The account the form signs in: the Ultra-only account's email while the mode is in effect.
    var email: String? {
        guard case .ultraOnly(let email, _, _) = coordinator.settingsState else { return nil }
        return email
    }

    /// Sign In. Nothing is sent without a password, or while a try runs.
    func submit() async {
        guard !isWorking, !password.isEmpty else {
            Self.logger.info("⟦ULTRA⟧ sign-in again ignored: no password, or a try is running")
            return
        }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do throws(UltraModeCoordinator.Failure) {
            try await coordinator.signInAgain(password: password)
            finish()
        } catch {
            switch Self.outcome(for: error) {
            case .signedIn:
                Self.logger.info("⟦ULTRA⟧ sign-in again: the account was already signed in")
                finish()
            case .wrongPassword:
                errorMessage = String(localized: UltraChoiceCopy.wrongPassword)
            case .nothing:
                Self.logger.info("⟦ULTRA⟧ sign-in again did not finish: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// What a failure means to the form (a busy or stopped call is never shown as the move-failed sentence).
    static func outcome(for failure: UltraModeCoordinator.Failure) -> Outcome {
        switch failure {
        case .wrongPassword: .wrongPassword
        case .notNeeded: .signedIn
        case .busy, .stopped, .signInAgain, .refused, .needsSyncUnlockAcknowledged, .upload, .profileNotFound, .syncLocked: .nothing
        }
    }

    private func finish() {
        password = ""
        onSignedIn()
    }
}

/// The sign-in-again form: the account, a secure field named Password, the failure line, and Sign In. Presentational: the
/// host owns the password, the failure and the call, so the choice sheet, Settings and the DEBUG preview draw the same form. Reads no
/// environment. At accessibility text sizes everything wraps and scrolls.
struct UltraSignInAgainForm: View {
    let email: String?
    @Binding var password: String
    let errorMessage: String?
    let isWorking: Bool
    let onSubmit: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(UltraChoiceCopy.signInAgainTitle)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let email {
                    Text(verbatim: email)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isWorking)
                    .onSubmit { if !password.isEmpty { onSubmit() } }
                if let errorMessage { SyncSetupErrorLine(message: errorMessage) }
                Button(action: onSubmit) {
                    Group {
                        if isWorking {
                            ProgressView()
                        } else {
                            Text("Sign In")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isWorking || password.isEmpty)
                // The spinner has no text: the button is still Sign In.
                .accessibilityLabel(Text("Sign In"))
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #endif
            }
            .padding()
            .frame(maxWidth: 520, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        // In the choice sheet the form replaces the choice in place, which VoiceOver does not hear as a new screen.
        .onAppear { AccessibilityNotification.ScreenChanged().post() }
    }
}
