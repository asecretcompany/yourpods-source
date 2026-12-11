import SwiftUI
import FirebaseAuth
import os

/// Why a `forkProfile` call failed — and therefore how loudly `forkAndSave`
/// reports it.
///
/// Forking is best-effort; a noncancelled local rename still requires durable retirement, and
/// "the destination profile already exists" and "the server refused the
/// request" are not the same event and must not share a log level. Until build
/// 75 the client sent `from`/`to` where the server reads
/// `sourceProfile`/`newProfile`, so *every* fork came back 400 and was logged as
/// though it were the benign 409 — a 100%-failure endpoint that looked like a
/// no-op for the life of the feature.
enum ProfileForkFailure: Equatable {
    /// HTTP 409 — the destination profile already exists server-side.
    /// `store.ForkProfile` is a pure `INSERT … SELECT` that rolls the whole
    /// transaction back on the unique-key violation, so the existing profile
    /// keeps its data; switching to it is safe.
    case destinationAlreadyExists
    /// The request was cancelled — nothing failed, so this must not be logged
    /// like a failure. That is this bug pointed the other way.
    case cancelled
    /// Anything else — the new profile was NOT seeded from the old one. Carries
    /// the error's description so the log names the status.
    case unexpected(String)

    init(_ error: Error) {
        // Cancellation first: it arrives as `CancellationError`, `URLError(.cancelled)`
        // or `YourPodsProError.requestCancelled` depending on how far the request
        // got, and `Error.isCancellationError` is the shared predicate for all
        // three (`Extensions/Error+Cancellation.swift:15`). Never hand-roll it.
        if error.isCancellationError {
            self = .cancelled
        } else if let proError = error as? YourPodsProError, case .conflict = proError {
            self = .destinationAlreadyExists
        } else {
            self = .unexpected(error.localizedDescription)
        }
    }
}

/// What a Sync Profile Name is allowed to contain.
///
/// This is the only string a user types that becomes a *server partition key*,
/// and two of the endpoints keyed on it (`/groups/sync`,
/// `/groups/assignments/sync`) are DELETE-then-INSERT full replaces. So a name
/// that does not survive the round trip through `?profileName=` does not merely
/// misfile the push — it erases whichever partition the mangled name lands on.
///
/// These five characters are the ones that *end or re-key a query parameter*
/// rather than travel inside one:
///
/// | char | what the server actually receives |
/// |---|---|
/// | `&` | `Work & Home` → `profileName=Work ` — the rest opens a new parameter |
/// | `=` | the parser splits on the first `=`, truncating the value |
/// | `+` | decodes to a space, so `rock+pop` and `rock pop` collapse into one partition |
/// | `?` | a second query delimiter, parsed inconsistently across stacks |
/// | `#` | starts the fragment — everything after it never leaves the client |
///
/// A leading `&` is the worst of them: the server sees `""`, which
/// `db.CanonicalProfileName` collapses to the default `yourpodspro` partition,
/// so this device's next groups push deletes the *default* profile's folders.
///
/// The client now percent-encodes the query value correctly
/// (`YourPodsProClient.encodedQueryValue`), which is what protects names that
/// already exist. This rule is the other half: it stops new ones being created
/// at all, including against a server whose own decoding differs from ours.
/// Neither half is sufficient alone.
enum SyncProfileNameRule {

    /// Declared in the order the message lists them, so the message is stable
    /// regardless of the order the characters appear in what the user typed.
    static let forbidden: [Character] = ["&", "=", "+", "?", "#"]

    /// The forbidden characters `name` contains, de-duplicated, in `forbidden`'s
    /// order. Empty means the name is acceptable.
    static func offendingCharacters(in name: String) -> [Character] {
        forbidden.filter { name.contains($0) }
    }

    /// The inline error to show under the field, or `nil` when the name is fine.
    ///
    /// Localized here rather than at the `Text`: the value lands in a `String?`
    /// state that is rendered with `Text(someString)`, and `Text` does not
    /// localize a `String`. A literal here would render English in all five
    /// languages — the exact shape `PlaybackAndAccountErrorCopyGuardTests`
    /// exists to stop.
    static func rejectionMessage(for name: String) -> String? {
        guard !offendingCharacters(in: name).isEmpty else { return nil }
        return String(
            localized: "profile.syncName.invalidCharacters",
            defaultValue: "A Sync Profile Name cannot contain & = + ? or #.",
            comment: "Inline error under the Sync Profile Name field when the typed name contains a character that would break the sync partition it names. Keep the five characters — & = + ? # — exactly as they are and do not translate or reorder them; they are literal keyboard characters, not words. 'Sync Profile Name' is the label of the field directly above and should match its translation."
        )
    }
}

/// Profile management view for gPodder sync accounts, Vault Mode, and YourPods Pro profiles.
/// - Shows which profile is currently active with a clear checkmark
/// - Tap a profile to edit its details
/// - Explicit "Sync Now" button to trigger sync
/// - Limits Vault Mode profiles to 1
struct ProfileSelectionView: View {
    /// When true, the Done button is disabled until at least one profile exists.
    var isOnboarding: Bool = false
    
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    // Needed to reach refreshAndSync — sync must go through the orchestrator factory
    // rather than calling individual steps.
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    // Read only to hand down to `SyncSetupView`, which the Add Account sheet presents. A sheet is its own window on
    // macOS and inherits nothing, not even what SettingsView injected here.
    @Environment(SubscriptionManager.self) private var subscriptionManager
    // The unlock gate. Also handed to the Add Account sheet: a macOS sheet window inherits no environment.
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.dismiss) private var dismiss

    @State private var profiles: [ServerProfile] = []
    @State private var showAddAccount = false
    @State private var showConnectToSync = false
    @State private var showUnlock = false
    /// The profile the user tried to switch to while sync was locked. Activated once they unlock.
    @State private var profileAwaitingUnlock: ServerProfile?
    /// The Ultra-only profile the listener asked to make active: it becomes the sync only by moving the library, once they confirm.
    @State private var profileAwaitingMove: ServerProfile?
    @State private var showMoveConfirmation = false
    /// The host of the sync the library moves from, read when the move is offered (after it the active profile is YourPods); nil for
    /// Vault, which gets the device line and no moved notice.
    @State private var moveSourceHost: String?
    /// The server this app no longer updates after a move, for the moved notice.
    @State private var movedFromHost: String?
    @State private var showsMovedNotice = false
    /// The move finished while another sheet was up: the notice waits for that sheet to go.
    @State private var movedNoticePending = false
    /// A move confirmed from this screen is running (its call, or the steps before it).
    @State private var isMovingHere = false
    /// Bumped when a move is confirmed, so a pushed edit screen goes back to the list, where the move's progress, a failure and the
    /// moved notice are shown.
    @State private var editScreenPopRequest = 0
    /// The swiped profiles whose removal would sign the Ultra-only account out, waiting for the listener's confirmation.
    @State private var profilesAwaitingDeletion: [String] = []
    @State private var showUltraDeleteConfirmation = false
    @State private var syncStatusMessage: String?
    @State private var isSyncing = false
    
    private var hasLocalProfile: Bool {
        profiles.contains { $0.isLocal }
    }
    
    private var hasProProfile: Bool {
        profiles.contains { $0.profileType == .yourpodsPro }
    }
    
    private var activeProfile: ServerProfile? {
        profiles.first { $0.id == settings.activeProfileId }
    }

    /// A move to YourPods is running, from this screen or another: nothing here may start a profile change that would abort it.
    private var isMoving: Bool { isMovingHere || playerManager.ultraMode?.isWorking == true }

    /// The profile the Ultra-only mode is in effect for, read from the resolver: its row says what it is for.
    private var ultraOnlyProfileID: String? { playerManager.ultraDeviceState?.currentUltraOnlyAccount?.profileID }

    /// The Vault profile the "Connect to Sync" section is for: the active one when it is Vault. While its sheet is open
    /// the section stays, whatever the flow makes active: a connection that activates a new profile (Keep It Separate)
    /// would otherwise remove the section, and the sheet with it, before the flow has finished.
    private var vaultProfileForConnect: ServerProfile? {
        if let active = activeProfile, active.isLocal { return active }
        return showConnectToSync ? profiles.first { $0.isLocal } : nil
    }
    
    var body: some View {
        NavigationStack {
            List {
                // Info section
                Section {
                    NavigationLink {
                        AboutSyncView()
                    } label: {
                        HStack {
                            Image(systemName: "info.circle.fill")
                                .foregroundColor(.blue)
                            Text("Learn about sync options")
                                .font(.subheadline)
                        }
                    }
                }
                
                // Profiles
                Section {
                    if profiles.isEmpty {
                        VStack(spacing: 8) {
                            Text("No profiles configured")
                                .foregroundStyle(.secondary)
                            Text("Add a sync profile to sync your subscriptions and progress across devices, or use Vault Mode — everything stays on this device, no sync required.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.vertical, 8)
                    } else {
                        ForEach(profiles) { profile in
                            NavigationLink {
                                EditProfileView(
                                    profile: profile,
                                    profiles: $profiles,
                                    onCommit: { candidate, password in
                                        try await commitProfile(candidate, password: password, updatePassword: true)
                                    },
                                    isActive: settings.activeProfileId == profile.id,
                                    onActivate: { try await activateProfile(profile) },
                                    onReconnect: { try await wireActiveProfile() },
                                    onDelete: nil,
                                    playerManager: playerManager,
                                    onRemove: { id, keepTranslations in
                                        try await removeProfiles([id], keepingPushedTranslations: keepTranslations)
                                    },
                                    isUltraOnly: ultraOnlyProfileID == profile.id,
                                    popRequest: editScreenPopRequest
                                )
                                .environment(subscriptionManager)
                            } label: {
                                ProfileRow(
                                    profile: profile,
                                    isActive: settings.activeProfileId == profile.id,
                                    isSyncing: isSyncing && settings.activeProfileId == profile.id && !profile.isLocal,
                                    isUltraOnly: ultraOnlyProfileID == profile.id
                                ) {
                                    runProfileAction { _ = try await activateProfile(profile) }
                                }
                            }
                            .buttonStyle(.plain)
                            // While a move runs: no Set Active, no edit screen, no swipe-delete.
                            .disabled(isMoving)
                            .deleteDisabled(isMoving)
                        }
                        .onDelete { indexSet in
                            // A swipe that would sign the Ultra-only account out asks first. Read for the
                            // swiped rows before anything goes; every other swipe deletes at once, as before.
                            let swiped = indexSet.compactMap { profiles.indices.contains($0) ? profiles[$0] : nil }
                            if playerManager.ultraDeviceState?.accountToRetire(removing: swiped) != nil {
                                profilesAwaitingDeletion = swiped.map(\.id)
                                showUltraDeleteConfirmation = true
                            } else {
                                runProfileAction { try await deleteProfiles(at: indexSet) }
                            }
                        }
                    }
                } header: {
                    Text("Your Profiles")
                }
                
                // Sync button (only if active profile is a server profile)
                if let active = activeProfile, !active.isLocal {
                    Section {
                        Button {
                            syncActiveProfile()
                        } label: {
                            HStack {
                                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                                Spacer()
                                if isSyncing {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                        .disabled(isSyncing)
                    }
                }
                
                // Vault → Sync promotion (only if active profile is local)
                if let vault = vaultProfileForConnect {
                    VaultToSyncSection(profile: vault, hasYourPodsProfile: hasProProfile, isPresented: $showConnectToSync) { message in
                        syncStatusMessage = message
                    }
                }
                
                // Sync status
                if let msg = syncStatusMessage {
                    Section {
                        Label(msg, systemImage: msg.contains("✓") ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .foregroundStyle(msg.contains("✓") ? .green : .orange)
                            .font(.caption)
                    }
                }
                
                // Add actions: the one sync-setup flow. It offers "Keep it on this iPhone" while no Vault
                // profile exists, and shows YourPods as "Already added" when a YourPods profile is here.
                Section {
                    Button {
                        showAddAccount = true
                    } label: {
                        Label("Add Account", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("Profiles")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: isOnboarding ? .confirmationAction : .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "checkmark",
                                          semantic: isOnboarding ? .confirm : .close) {
                        if isOnboarding {
                            settings.hasCompletedOnboarding = true
                        }
                        dismiss()
                    }
                    .disabled((isOnboarding && profiles.isEmpty) || isMoving)
                }
            }
            // However the Connect to Sync sheet closed (the flow ended, or it was swiped away), the list reloads: a library
            // converted before a failed upload must not show as Vault, and a new profile must appear.
            .onChange(of: showConnectToSync) { _, isShowing in
                if !isShowing { runProfileAction { try await loadProfiles() } }
            }
            .sheet(isPresented: $showAddAccount, onDismiss: { runProfileAction { try await loadProfiles() } }) {
                SyncSetupView(entry: .addAccount(offersLocal: !hasLocalProfile, hasYourPodsProfile: hasProProfile),
                              onCreateVault: { try await addLocalProfile() }) { _ in
                    showAddAccount = false
                }
                // A Mac sheet inherits no environment (MacSheetEnvironmentSweepTests).
                .environment(settings)
                .environment(podcastManager)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(subscriptionManager)
                .environment(entitlements)
            }


            .onAppear {
                runProfileAction {
                    try await loadProfiles()
                    try await wireActiveProfile()
                }
            }
            #if os(macOS)
            .frame(minWidth: 500, minHeight: 450)
            #endif
        }
        // On the NavigationStack, not the list: EditProfileView's Activate button calls activateProfile while
        // it is pushed, and a sheet attached to the root list does not present from there.
        .syncUnlockSheet(isPresented: $showUnlock, entitlements: entitlements) {
            guard let profile = profileAwaitingUnlock else { return }
            profileAwaitingUnlock = nil
            runProfileAction { _ = try await activateProfile(profile) }
        }
        // "Set Active" on the Ultra-only profile: YourPods becomes the sync only by moving the
        // library, after the listener confirms. On the NavigationStack for the same reason as the unlock sheet.
        .alert(Text(UltraChoiceCopy.activateTitle), isPresented: $showMoveConfirmation, presenting: profileAwaitingMove) { profile in
            Button("Cancel", role: .cancel) { profileAwaitingMove = nil }
            Button {
                profileAwaitingMove = nil
                // Read before the move: afterwards the active profile is YourPods.
                let host = moveSourceHost
                guard let coordinator = playerManager.ultraMode else {
                    Logger(subsystem: "com.yourpods", category: "ultra")
                        .error("⟦ULTRA⟧ the move was confirmed but the app built no Ultra mode coordinator: nothing changed")
                    return
                }
                // Back to the list first: the progress, a failure and the moved notice are shown there, not on the edit screen.
                editScreenPopRequest += 1
                Task {
                    // Only this tap's own move shows its progress: with another Ultra change running, this tap starts nothing.
                    guard !coordinator.isWorking else {
                        Logger(subsystem: "com.yourpods", category: "ultra")
                            .info("⟦ULTRA⟧ the move was confirmed while another Ultra change runs: nothing started")
                        return
                    }
                    isMovingHere = true
                    defer { isMovingHere = false }
                    syncStatusMessage = String(localized: UltraChoiceCopy.working)
                    do throws(UltraModeCoordinator.Failure) {
                        try await coordinator.moveLibrary(profileID: profile.id)
                        syncStatusMessage = nil
                        if let host { movedFromHost = host; movedNoticePending = true; presentMovedNoticeIfFree() }
                    } catch {
                        Logger(subsystem: "com.yourpods", category: "ultra")
                            .info("⟦ULTRA⟧ the profile list's move did not happen: \(error.localizedDescription, privacy: .public)")
                        syncStatusMessage = Self.moveFailureMessage(for: error)
                    }
                }
            } label: {
                Text(UltraChoiceCopy.activateConfirm)
            }
        } message: { _ in
            if let host = moveSourceHost {
                Text(UltraChoiceCopy.activateBody(host: host))
            } else {
                Text(UltraChoiceCopy.activateBodyVault(SyncChoiceDevice.current))
            }
        }
        .alert("Delete Profile?", isPresented: $showUltraDeleteConfirmation) {
            Button("Cancel", role: .cancel) { profilesAwaitingDeletion = [] }
            Button("Delete", role: .destructive) {
                let ids = profilesAwaitingDeletion
                profilesAwaitingDeletion = []
                runProfileAction { try await removeProfiles(ids) }
            }
        } message: {
            Text(UltraChoiceCopy.deleteBody)
        }
        // After a move from a server: this app no longer updates it. The notice reads no environment, so a Mac sheet needs none. A
        // notice that finished while another sheet was up is presented when that sheet goes.
        .onChange(of: showAddAccount || showUnlock || showConnectToSync) { _, _ in presentMovedNoticeIfFree() }
        // A running move is not swiped away with the screen: its notice is the only place that says the old server is no longer updated.
        .interactiveDismissDisabled(isMoving)
        .sheet(isPresented: $showsMovedNotice) {
            UltraMovedNotice(host: movedFromHost ?? "", onDone: { showsMovedNotice = false })
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 560)
                #endif
        }
    }
    
    /// What the status line says after a failed move to YourPods: nothing for a second tap while a move runs (`busy`) or a move no
    /// longer needed (`notNeeded`), otherwise the failure's own sentence. After a failure the active profile and the mode are as they
    /// were (`UltraModeCoordinator.moveLibrary`): nothing here repairs anything.
    static func moveFailureMessage(for failure: UltraModeCoordinator.Failure) -> String? {
        switch failure {
        case .busy, .notNeeded: nil
        case .refused, .needsSyncUnlockAcknowledged, .signInAgain, .wrongPassword, .upload, .profileNotFound, .syncLocked, .stopped:
            failure.errorDescription
        }
    }

    /// Shows the moved notice once no other sheet of this screen is up; until then it waits (`movedNoticePending`).
    private func presentMovedNoticeIfFree() {
        guard movedNoticePending, !showAddAccount, !showUnlock, !showConnectToSync else { return }
        movedNoticePending = false
        showsMovedNotice = true
    }

    // MARK: - Profile Actions
    
    private func runProfileAction(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() }
            catch {
                Logger(subsystem: "com.yourpods", category: "ProfileUI").error("Profile change was not committed: \(error.localizedDescription)")
            }
        }
    }

    private func profileClient(_ profile: ServerProfile?, password: String? = nil) -> (any SyncClient)? {
        guard let profile, !profile.isLocal, let baseUrl = profile.baseUrl, let username = profile.username else { return nil }
        if profile.profileType == .yourpodsPro {
            return YourPodsProClient(baseUrl: baseUrl, authProvider: FirebaseAuthProvider())
        }
        return GPodderClient(baseUrl: baseUrl, username: username,
            password: password ?? KeychainHelper.shared.password(forProfileId: profile.id) ?? "",
            deviceId: profile.deviceId, flavor: profile.profileType == .gpodderNet ? .gpodderNet : .nextcloud)
    }

    /// The profile appearing wires: the active one, never a fallback. No active profile means Vault (the active one was
    /// deleted and the rest need the Sync Unlock), and activating `profiles.first` here skipped
    /// the `SyncUnlockGate` check `activateProfile` runs.
    static func wireTarget(activeProfileId: String?, profiles: [ServerProfile]) -> ServerProfile? {
        profiles.first { $0.id == activeProfileId }
    }

    private func wireActiveProfile() async throws {
        let oldID = settings.activeProfileId
        guard let active = Self.wireTarget(activeProfileId: oldID, profiles: profiles) else { return }
        let client = profileClient(active)
        try await podcastManager.withDiscoveryBindingPublication(profile: active, activeProfileID: active.id, client: client) {
            guard settings.activeProfileId == oldID,
                  ServerProfile.loadSaved().contains(active) else { throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged }
            settings.activeProfileId = active.id
            podcastManager.switchActiveProfile(to: active.id)
            podcastManager.setSyncClient(client, deviceId: active.deviceId)
        }
    }
    
    @discardableResult
    private func activateProfile(_ profile: ServerProfile) async throws -> Bool {
        // The Ultra-only profile is the Ultra account, never made the sync here: it becomes the
        // sync only by moving the library, which the alert offers. Every activation from this screen reaches this line first.
        if UltraChoicePolicy.activation(of: profile, ultraOnly: playerManager.ultraDeviceState?.currentUltraOnlyAccount) == .confirmMove {
            guard playerManager.ultraMode != nil else {
                Logger(subsystem: "com.yourpods", category: "ultra")
                    .error("⟦ULTRA⟧ Set Active on the Ultra-only profile refused: the app built no Ultra mode coordinator")
                return false
            }
            moveSourceHost = activeProfile.flatMap { $0.isLocal ? nil : (UltraAccountResolver.host(of: $0.baseUrl) ?? $0.name) }
            profileAwaitingMove = profile
            showMoveConfirmation = true
            return false
        }
        if SyncUnlockGate.needsUnlock(for: profile, entitlements: entitlements) {
            profileAwaitingUnlock = profile
            showUnlock = true
            return false
        }
        if settings.activeProfileId != profile.id { podcastManager.cancelActiveSync() }
        let client = profileClient(profile)
        try await podcastManager.withDiscoveryBindingPublication(profile: profile, activeProfileID: profile.id, client: client) {
            guard ServerProfile.loadSaved().contains(profile) else { throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged }
            settings.activeProfileId = profile.id
            syncStatusMessage = nil
            podcastManager.switchActiveProfile(to: profile.id)
            podcastManager.setSyncClient(client, deviceId: profile.deviceId)
            podcastManager.loadSubscriptions()
        }
        if !profile.isLocal { syncActiveProfile() }
        else {
            syncStatusMessage = "Vault Mode activated ✓"
            Task {
                try? await Task.sleep(for: .seconds(3))
                syncStatusMessage = nil
            }
        }
        return true
    }
    
    private func syncActiveProfile() {
        isSyncing = true
        syncStatusMessage = "Syncing subscriptions..."
        Task {
            // Start a progress-polling task to show real-time feedback
            let progressTask = Task { @MainActor in
                while !Task.isCancelled {
                    if let progress = podcastManager.subscriptionSyncProgress {
                        syncStatusMessage = "Syncing \(progress.completed) of \(progress.total) subscriptions..."
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            
            // Route through refreshAndSync, not the individual steps. Calling
            // syncSubscriptions + syncEpisodeActions directly synced exactly those two
            // things and nothing else — no playback positions, no queue, no settings, no
            // notes — so the Sync button could not fix the state users press it to fix.
            // It also skipped the orchestrator factory, and passed no strategy, so it
            // silently resolved as .serverWins whatever the user had chosen.
            podcastManager.lastSyncError = nil
            // Under Ask the conflicts come back to the caller; dropping them would never show the sheet.
            let strategy = settings.syncConflictStrategy
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settings,
                strategy: strategy
            )
            playerManager.deliverConflicts(conflicts, strategy: strategy)
            progressTask.cancel()
            // refreshAndSync does not throw — it reports through lastSyncError — so
            // reporting success unconditionally would claim a sync that may not have
            // happened. That is the failure mode this check exists for.
            if let failure = podcastManager.lastSyncError {
                syncStatusMessage = "Sync failed: \(failure)"
            } else {
                syncStatusMessage = "Sync complete ✓"
            }
            isSyncing = false
            Task {
                try? await Task.sleep(for: .seconds(5))
                syncStatusMessage = nil
            }
        }
    }
    
    private func addLocalProfile() async throws {
        guard !hasLocalProfile else { return }
        try await commitProfile(ServerProfile(name: "Vault Mode"), activate: true)
        syncStatusMessage = "Vault Mode activated ✓"
        Task {
            try? await Task.sleep(for: .seconds(3))
            syncStatusMessage = nil
        }
    }
    
    /// Build values first; no observable profile field or saved binding changes before its receipt.
    private func commitProfile(_ candidate: ServerProfile, password: String? = nil,
                               updatePassword: Bool = false, activate: Bool = false) async throws {
        let original = ServerProfile.loadSaved()
        var updated = original
        let previous = updated.first { $0.id == candidate.id }
        if let index = updated.firstIndex(where: { $0.id == candidate.id }) { updated[index] = candidate }
        else { updated.append(candidate) }
        let encoded = try JSONEncoder().encode(updated)
        let oldID = settings.activeProfileId
        let nextID = activate ? candidate.id : oldID
        let target = updated.first { $0.id == nextID }
        let changesActive = nextID != oldID || nextID == candidate.id
        let client = changesActive ? profileClient(target,
            password: updatePassword ? (password ?? "") : nil) : podcastManager.currentSyncClient
        var retired: Set<String> = []
        if let previous {
            let oldOwner = EpisodeDiscoveryOwner.key(profile: previous, activeProfileID: previous.id)
            if oldOwner != EpisodeDiscoveryOwner.key(profile: candidate, activeProfileID: candidate.id) { retired.insert(oldOwner) }
        }
        if changesActive && (!retired.isEmpty || nextID != oldID) { podcastManager.cancelActiveSync() }
        try await podcastManager.withDiscoveryBindingPublication(profile: target, activeProfileID: nextID,
            client: client, retiringOwners: retired) {
            guard ServerProfile.loadSaved() == original, settings.activeProfileId == oldID else {
                throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
            }
            if updatePassword && !candidate.isLocal {
                if let password { KeychainHelper.shared.save(password: password, forProfileId: candidate.id) }
                else { KeychainHelper.shared.deletePassword(forProfileId: candidate.id) }
            }
            UserDefaults.standard.set(encoded, forKey: "serverProfiles")
            profiles = updated
            if changesActive {
                settings.activeProfileId = nextID
                podcastManager.switchActiveProfile(to: nextID)
                podcastManager.setSyncClient(client, deviceId: target?.deviceId ?? "local")
                podcastManager.loadSubscriptions()
            }
        }
    }

    private func deleteProfiles(at indexSet: IndexSet) async throws {
        let ids = indexSet.compactMap { profiles.indices.contains($0) ? profiles[$0].id : nil }
        try await removeProfiles(ids)
    }

    /// All delete surfaces share this boundary, including inactive removal and account/password cleanup.
    private func removeProfiles(_ ids: [String], keepingPushedTranslations: Bool = false) async throws {
        let original = ServerProfile.loadSaved()
        let removed = original.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        let remaining = original.filter { !ids.contains($0.id) }
        let encoded = try JSONEncoder().encode(remaining)
        // Ultra: read before the profiles go, because afterwards the resolver reads the mode as absent. Only the
        // profile the Ultra-only mode is in effect for yields an account; with the mode absent this is nil and nothing below signs out.
        let retiring = playerManager.ultraDeviceState?.accountToRetire(removing: removed)
        let oldID = settings.activeProfileId
        let removesActive = oldID.map(ids.contains) ?? false
        // While the Ultra-only mode is in effect its profile is never promoted to be the sync profile: the chooser sees
        // `remaining` without it, and falls back as it does when nothing can be activated. With the mode absent it sees `remaining`.
        let candidates = playerManager.ultraDeviceState?.promotableProfiles(from: remaining) ?? remaining
        let target = removesActive ? SyncUnlockGate.nextActiveProfile(from: candidates, entitlements: entitlements)
            : remaining.first { $0.id == oldID }
        let nextID = removesActive ? target?.id : oldID
        let client = removesActive ? profileClient(target) : podcastManager.currentSyncClient
        let retired = Set(removed.map { EpisodeDiscoveryOwner.key(profile: $0, activeProfileID: $0.id) })
        if removesActive { podcastManager.cancelActiveSync() }
        try await podcastManager.withDiscoveryBindingPublication(profile: target, activeProfileID: nextID,
            client: client, retiringOwners: retired) {
            guard ServerProfile.loadSaved() == original, settings.activeProfileId == oldID else {
                throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
            }
            for profile in removed {
                KeychainHelper.shared.deletePassword(forProfileId: profile.id)
                podcastManager.clearProfileData(profileId: profile.id, keepingPushedTranslations: keepingPushedTranslations)
            }
            UserDefaults.standard.set(encoded, forKey: "serverProfiles")
            profiles = remaining
            if removesActive {
                settings.activeProfileId = nextID
                podcastManager.switchActiveProfile(to: nextID)
                podcastManager.setSyncClient(client, deviceId: target?.deviceId ?? "local")
                podcastManager.loadSubscriptions()
            }
        }
        // Deleting the Ultra-only account's profile signs it out, clears the mode and clears Ultra's device state. It runs BEFORE the
        // prune: with the profile gone the mode reads absent while the session's Pro is still the Ultra account's, and a prune that
        // re-applied the Sync Unlock gate then would admit a locked gPodder profile until the sign-out. The funnel is shared with
        // Delete My Account and Change Password, which sign out first: the second sign-out is a no-op.
        if let retiring {
            await playerManager.ultraDeviceState?.retire(account: retiring, signOut: {
                await FirebaseAuthProvider().signOut()
                subscriptionManager.signOut()
            })
        }
        entitlements.pruneAccountVerdicts()
        // With nothing to retire the order is as before: a mode that names a removed profile but is not in effect is cleared alone.
        if retiring == nil {
            if let ultraDeviceState = playerManager.ultraDeviceState {
                ultraDeviceState.forgetMode(ifNaming: removed)
            } else if let stored = settings.ultraOnlyProfileID, removed.contains(where: { $0.id == stored }) {
                Logger(subsystem: "com.yourpods", category: "ultra")
                    .error("⟦ULTRA⟧ the Ultra-only profile was removed but the app built no Ultra device state: nothing was signed out or cleared")
            }
        }
        if removesActive, let target, !target.isLocal { syncActiveProfile() }
    }

    private func loadProfiles() async throws {
        let original = ServerProfile.loadSaved()
        var decoded = original
        var retired: Set<String> = []
        for index in decoded.indices where decoded[index].profileType == .yourpodsPro && decoded[index].proProfileName == "yourpodspro" {
            let old = decoded[index]
            retired.insert(EpisodeDiscoveryOwner.key(profile: old, activeProfileID: old.id))
            decoded[index].proProfileName = "yourpodssync"
            decoded[index].deviceId = "yourpodssync"
        }
        guard !retired.isEmpty else { profiles = decoded; return }
        profiles = original
        let encoded = try JSONEncoder().encode(decoded)
        let oldID = settings.activeProfileId
        let target = decoded.first { $0.id == oldID }
        let activeChanged = original.first { $0.id == oldID } != target
        let client = activeChanged ? profileClient(target) : podcastManager.currentSyncClient
        if activeChanged { podcastManager.cancelActiveSync() }
        try await podcastManager.withDiscoveryBindingPublication(profile: target, activeProfileID: oldID,
            client: client, retiringOwners: retired) {
            guard ServerProfile.loadSaved() == original, settings.activeProfileId == oldID else {
                throw PodcastManager.DiscoveryPublicationError.savedProfilesChanged
            }
            UserDefaults.standard.set(encoded, forKey: "serverProfiles")
            profiles = decoded
            if activeChanged { podcastManager.setSyncClient(client, deviceId: target?.deviceId ?? "local") }
        }
    }

}

// MARK: - Profile Row

private struct ProfileRow: View {
    let profile: ServerProfile
    let isActive: Bool
    let isSyncing: Bool
    /// The profile is the Ultra-only account (the mode is in effect for it): the caption says so in place of the sync line.
    var isUltraOnly: Bool = false
    let onSetActive: () -> Void
    
    var body: some View {
        HStack(spacing: 12) {
            // Icon
            Image(systemName: profileIcon)
                .foregroundColor(profileColor)
                .font(.title3)
                .frame(width: 32)
            
            // The Ultra-only row reads its texts as one label, the "Used for Ultra only" status included; the Set Active button stays
            // its own element. Every other row keeps today's accessibility tree.
            if isUltraOnly {
                details
                    .accessibilityElement(children: .combine)
            } else {
                details
            }
            
            Spacer()
            
            // Active indicator / set active button
            if isSyncing {
                ProgressView()
                    .controlSize(.small)
            } else if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.title3)
            } else {
                Button {
                    onSetActive()
                } label: {
                    Text("Set Active")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }
    
    /// The name, server, user and kind of sync, in that order.
    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(profile.name)
                .font(.body.bold())
                .foregroundColor(.primary)
            
            if let baseUrl = profile.baseUrl {
                Text(baseUrl)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            
            if let username = profile.username {
                Text("User: \(username)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            
            if profile.isLocal {
                Text("On-device only · No sync required")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else if profile.profileType == .yourpodsPro {
                if isUltraOnly {
                    Text(UltraChoiceCopy.status)
                        .font(.caption2)
                        .foregroundStyle(.purple)
                } else {
                    Text("YourPods Sync · \(profile.proProfileName)")
                        .font(.caption2)
                        .foregroundStyle(.purple)
                }
            } else if profile.profileType == .gpodderNet {
                Text("gpodder.net · Public sync service")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if profile.profileType == .gpodder {
                Text("Nextcloud / Self-Hosted")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
    }

    private var profileIcon: String {
        if profile.isLocal { return "lock.iphone" }
        switch profile.profileType {
        case .yourpodsPro: return "star.circle"
        case .gpodderNet: return "globe"
        case .gpodder: return "server.rack"
        }
    }
    
    private var profileColor: Color {
        if profile.isLocal { return .blue }
        switch profile.profileType {
        case .yourpodsPro: return .purple
        case .gpodderNet: return .orange
        case .gpodder: return .green
        }
    }
}

// MARK: - Edit Profile Sheet

/// Pushed via NavigationLink — no sheet-in-sheet issues.
struct EditProfileView: View {
    let profile: ServerProfile
    @Binding var profiles: [ServerProfile]
    let onCommit: @MainActor (ServerProfile, String?) async throws -> Void
    let isActive: Bool
    let onActivate: @MainActor () async throws -> Bool
    let onReconnect: @MainActor () async throws -> Void
    let onDelete: (() -> Void)?
    /// Handed down by the parent, so the account deletion reaches the saved lists (`savedListEngine`) without an environment read.
    let playerManager: PlayerManager
    /// Parent owns guarded metadata retirement, saved-profile publication and active-profile repair.
    let onRemove: @MainActor (String, Bool) async throws -> Void
    /// The profile is the Ultra-only account: deleting it signs that account out, which the delete confirmation says.
    var isUltraOnly: Bool = false
    /// Bumped by the list when a move to YourPods is confirmed: this screen goes back to the list, where the move is shown.
    var popRequest: Int = 0
    
    @Environment(\.dismiss) private var dismiss
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    /// Optional: a macOS sheet inherits no environment, and a required read of a missing object traps. Without it the Delete My
    /// Account confirmation asks the server instead.
    @Environment(UltraOfferModel.self) private var ultraOffer: UltraOfferModel?
    
    @State private var profileName: String = ""
    @State private var serverUrl: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var deviceId: String = "yourpods-ios"
    @State private var proProfileName: String = "yourpodssync"
    @State private var pendingProProfileName: String = ""
    /// Inline rejection for the Sync Profile Name field. Set by `saveChanges()`,
    /// cleared the moment the user edits the field again.
    @State private var proProfileNameError: String?
    @State private var savePassword: Bool = true
    @State private var showSavedConfirmation = false
    @State private var showDeleteConfirmation = false
    @State private var showForkAlert = false
    @State private var isForkingProfile = false
    
    // Account deletion (Pro only)

    /// The word the user types to confirm permanent account deletion.
    ///
    /// The prompt, the field placeholder, the VoiceOver hint and the comparison
    /// that unlocks the button all read this one value. They used to be four
    /// separate literals, three of them localizable and the fourth — the
    /// comparison — hardcoded English, so translating the app would have made
    /// account deletion impossible in every translated language.
    static let deleteConfirmationWord = String(
        localized: "account.delete.confirmWord",
        defaultValue: "DELETE",
        comment: "The exact word the user must type to confirm permanent account deletion. Translate it, but keep it ONE all-capitals word with no spaces or punctuation — the app compares the typed text against this string character for character, and the field force-uppercases what is typed.")

    @State private var showDeleteAccount = false
    @State private var deleteConfirmation = ""
    @State private var deleteReason = ""
    @State private var isDeletingAccount = false
    @State private var deleteAccountError: String?
    /// The Apple-billing line of the confirmation; nil when there is nothing to warn about or no answer yet.
    @State private var deletionWarning: AccountDeletionWarning?
    @State private var accountCleanup = AccountProfileCleanup()
    /// The deleted account's saved-list key (`SavedListAccountKey`), read while it is still signed in. A retry of the local
    /// cleanup is signed out by then, so it uses this one.
    @State private var deletedListAccount: String?
    @State private var showDataTransparency = false

    // GDPR Export
    @State private var isExportingData = false
    @State private var exportError: String?
    @State private var exportFileURL: URL?
    
    // Login Flow re-authentication (Nextcloud only)
    @StateObject private var loginCoordinator = LoginFlowCoordinator()

    private var isProProfile: Bool { profile.profileType == .yourpodsPro }
    
    private var isInsecure: Bool {
        serverUrl.lowercased().hasPrefix("http://")
    }
    
    var body: some View {
        Form {
            if !accountCleanup.needsLocalCleanup {
                Section("Profile") {
                    TextField("Profile Name", text: $profileName)
                
                    if !isActive {
                        Button("Set as Active Profile") {
                            Task {
                                do { if try await onActivate() { dismiss() } }
                                catch { logProfileFailure(error) }
                            }
                        }
                    } else {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text("Active Profile")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            
                if !profile.isLocal {
                    serverAndCredentialsSections
                }

                Section {
                    Button {
                        Task { await saveChanges() }
                    } label: {
                        HStack {
                            Text("Save")
                                .fontWeight(.semibold)
                            Spacer()
                            if showSavedConfirmation {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                            }
                        }
                    }
                }

                // Change Password (YourPods Sync only)
                if isProProfile {
                    Section {
                        NavigationLink {
                            ChangePasswordView(profile: profile) {
                                try await onRemove(profile.id, false)
                                onDelete?()
                                dismiss()
                            }
                            .environment(subscriptionManager)
                        } label: {
                            Label("Change Password", systemImage: "lock.rotation")
                        }
                    }
                }

                // GDPR Data Export (Pro only)
                if isProProfile {
                    gdprExportSection
                }

                // Delete profile
                Section {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        HStack {
                            Spacer()
                            Label("Delete Profile", systemImage: "trash")
                            Spacer()
                        }
                    }
                } footer: {
                    if isProProfile {
                        Text("Deleting a profile disconnects this device. Your account and synced data remain on the server.")
                    }
                }

            }
            
            // Delete Account (Pro only — permanently destroys the server account)
            if isProProfile {
                Section {
                    if accountCleanup.needsLocalCleanup {
                        Text("account.cleanup.deletedPending", comment: "Account deletion succeeded on the server, but this device still has its local profile. Retry only finishes removing that profile; it never sends account deletion again.")
                        Button("Retry") { Task { await performAccountDeletion() } }
                            .disabled(isDeletingAccount)
                    } else if !showDeleteAccount {
                        Button(role: .destructive) {
                            withAnimation { showDeleteAccount = true }
                        } label: {
                            HStack {
                                Spacer()
                                Label("Delete My Account", systemImage: "person.crop.circle.badge.minus")
                                Spacer()
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Danger Zone", systemImage: "exclamationmark.triangle.fill")
                                .font(.headline)
                                .foregroundStyle(.red)
                            
                            Text("This will permanently delete your YourPods Sync account and all synced data — subscriptions, playback history, and any other data stored on the server. This cannot be undone.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)

                            // Deleting the account does not cancel a subscription Apple bills. Shown when
                            // the answer says so; the delete never waits for it.
                            if let deletionWarning {
                                Text(deletionWarning.message())
                                    .font(.subheadline.weight(.semibold))
                                    .accessibilityLabel(String(localized: deletionWarning.message()))
                            }
                            
                            Text("A minimal record (hashed email + deletion date) is retained for 3 years per legal requirements.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        
                        TextField("Why are you leaving? (optional)", text: $deleteReason)
                            .font(.subheadline)
                        
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "account.delete.confirmPrompt",
                                        defaultValue: "Type \(Self.deleteConfirmationWord) to confirm:",
                                        comment: "Instruction above the account-deletion confirmation field. Argument 1 is the confirmation word itself, already localized."))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            // The label goes through the closure form rather
                            // than an empty title string: `TextField("", …)`
                            // extracts the empty literal as a catalog key, and
                            // an empty key is not a translatable string.
                            TextField(text: $deleteConfirmation,
                                      prompt: Text(verbatim: Self.deleteConfirmationWord)) {
                                Text("Confirmation field")
                            }
                                #if os(iOS)
                                .textInputAutocapitalization(.characters)
                                #endif
                                .autocorrectionDisabled()
                                .accessibilityLabel("Confirmation field")
                                .accessibilityHint(String(localized: "a11y.account.delete.confirmHint",
                                                          defaultValue: "Type the word \(Self.deleteConfirmationWord) in all capitals to confirm account deletion",
                                                          comment: "VoiceOver hint on the account-deletion confirmation field. Argument 1 is the confirmation word, already localized."))
                        }
                        
                        if let error = deleteAccountError {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                                .font(.caption)
                        }
                        
                        HStack {
                            Button("Cancel") {
                                withAnimation {
                                    showDeleteAccount = false
                                    deleteConfirmation = ""
                                    deleteReason = ""
                                    deleteAccountError = nil
                                }
                            }
                            .foregroundStyle(.secondary)
                            
                            Spacer()
                            
                            Button(role: .destructive) {
                                Task { await performAccountDeletion() }
                            } label: {
                                HStack {
                                    if isDeletingAccount {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Text("Permanently Delete")
                                        .fontWeight(.semibold)
                                }
                            }
                            .disabled(deleteConfirmation != Self.deleteConfirmationWord || isDeletingAccount)
                            .accessibilityLabel("Permanently delete account")
                            #if os(macOS)
                            .accessibilityHint(isDeletingAccount ? "Deleting account" : "Permanently deletes your YourPods Sync account and all data")
                            #else
                            .accessibilityHint(isDeletingAccount ? "Deleting account" : "Double-tap to permanently delete your YourPods Sync account and all data")
                            #endif
                        }
                    }
                } header: {
                    if showDeleteAccount {
                        Text("Delete Account")
                    }
                } footer: {
                    if !accountCleanup.needsLocalCleanup {
                        Text("Unlike Delete Profile (which only disconnects this device), deleting your account permanently removes your YourPods Sync account and all data from the server. This cannot be undone.")
                    }
                }
            }
        }
        .navigationTitle("Edit Profile")
        #if os(iOS)
        .inlineNavigationBarTitle()
        .scrollDismissesKeyboard(.interactively)
        #else
        // On macOS, the sheet has a fixed size — give it enough room for all fields.
        .frame(minWidth: 420, minHeight: 480)
        #endif
        .onChange(of: popRequest) { _, _ in dismiss() }
        .alert("Delete Profile?", isPresented: $showDeleteConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                Task { await deleteProfile() }
            }
        } message: {
            if isUltraOnly {
                Text(verbatim: String(localized: "This will remove \"\(profile.name)\" and its saved credentials. This cannot be undone.")
                     + " " + String(localized: UltraChoiceCopy.deleteBody))
            } else {
                Text("This will remove \"\(profile.name)\" and its saved credentials. This cannot be undone.")
            }
        }
        .alert("Change Sync Profile?", isPresented: $showForkAlert) {
            Button("Cancel", role: .cancel) {
                // Revert to original name
                proProfileName = profile.proProfileName
            }
            Button("Change Profile") {
                Task { await forkAndSave() }
            }
        } message: {
            Text("Changing your Sync Profile Name to \"\(pendingProProfileName)\" will link this device to a new shared profile. Devices with the old name will stay on \"\(profile.proProfileName)\".")
        }
        .fileExport(url: $exportFileURL)
        // The confirmation's Apple-billing line, never waited for. When the confirmation opens, the offer model's answer gives the line
        // at once (only when the profile being deleted is the active account), then one fetch through the client the delete itself
        // uses replaces it. The loader drops the answer of an open that was closed.
        .task(id: showDeleteAccount) {
            deletionWarning = nil
            guard showDeleteAccount, isProProfile else { return }
            await UltraOfferModel.loadAccountDeletionWarning(
                remembered: isActive ? ultraOffer?.activeAccountOffer : nil,
                api: SyncClientFactory.accountClient(wired: podcastManager.currentSyncClient, profile: profile)
            ) { warning in
                deletionWarning = warning
            }
        }
        .onAppear {
            profileName = profile.name
            serverUrl = profile.baseUrl ?? ""
            username = profile.username ?? ""
            password = KeychainHelper.shared.password(forProfileId: profile.id) ?? ""
            deviceId = profile.deviceId
            proProfileName = profile.proProfileName
        }
        .onChange(of: loginCoordinator.state) { _, newState in
            if case .success(_, _, let appPassword) = newState {
                // Save writes `password`: without this it would put the old (possibly revoked) app password back.
                (username, password) = Self.credentials(after: newState, username: username, password: password)
                Task {
                    do {
                        KeychainHelper.shared.save(password: appPassword, forProfileId: profile.id)
                        if isActive { try await onReconnect() }
                        withAnimation { showSavedConfirmation = true }
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        showSavedConfirmation = false
                    } catch { logProfileFailure(error) }
                }
            }
        }
    }
    
    /// The login name and password Save will write after the Login Flow reaches `state`: the new app password and its
    /// login name once the flow succeeds, the fields' current values otherwise.
    static func credentials(after state: LoginFlowCoordinator.State, username: String, password: String)
        -> (username: String, password: String) {
        if case .success(_, let loginName, let appPassword) = state { return (loginName, appPassword) }
        return (username, password)
    }

    private func logProfileFailure(_ error: Error) {
        Logger(subsystem: "com.yourpods", category: "ProfileUI").error("Profile change was not committed: \(error.localizedDescription)")
    }
    
    private func deleteProfile() async {
        do {
            try await onRemove(profile.id, false)
            onDelete?()
            dismiss()
        } catch { logProfileFailure(error) }
    }

    /// Server-first account deletion. Once success is known, retries only finish this device's cleanup.
    private func performAccountDeletion() async {
        guard !isDeletingAccount, !accountCleanup.isComplete else { return }
        let logger = Logger(subsystem: "com.yourpods", category: "AccountDeletion")
        isDeletingAccount = true
        defer { isDeletingAccount = false }
        deleteAccountError = nil
        // The saved lists' key for the account being deleted: this profile's own server and the Firebase UID signed in now,
        // since the deletion is made signed in to that account. Read before the remote delete and the sign-out; a retry, signed
        // out by then, reads nil and keeps the first try's.
        if let key = playerManager.savedListEngine?.accountKey(for: profile) { deletedListAccount = key }
        do {
            if !accountCleanup.needsLocalCleanup {
                // A paused account can still use /account/*; no wired sync client is required.
                guard let proClient = SyncClientFactory.accountClient(wired: podcastManager.currentSyncClient, profile: profile) else {
                    deleteAccountError = AccountErrorCopy.notConnected
                    return
                }
                let reason = deleteReason.trimmingCharacters(in: .whitespacesAndNewlines)
                try await accountCleanup.performRemote {
                    try await proClient.deleteAccount(reason: reason.isEmpty ? nil : reason)
                }
            }
            // The remote delete is confirmed (just now, or on an earlier try). Every saved list forgets this account (planner's
            // call 14): no base is kept for an account that is gone, and a tombstone owed only to it is purged. The key is the
            // deleted profile's own: it need not be the active one. Idempotent, so the retry repeats it harmlessly.
            if let deletedListAccount {
                playerManager.savedListEngine?.library.forgetAccount(deletedListAccount)
            } else {
                logger.notice("Account deletion: no saved-list key for the account (no Firebase user signed in), so no bases to forget")
            }
            // Never repeats the remote delete after a confirmed success, even if local retirement fails.
            await FirebaseAuthProvider().signOut()
            subscriptionManager.signOut()
            try await accountCleanup.finishLocal {
                try await onRemove(profile.id, true)
            }
            // Once more: a sync pass still out at the deletion may have applied a base for this account since. Idempotent.
            if let deletedListAccount {
                playerManager.savedListEngine?.library.forgetAccount(deletedListAccount)
            }
            logger.info("Account deletion completed — local cleanup done")
            onDelete?()
            dismiss()
        } catch {
            if accountCleanup.needsLocalCleanup {
                logger.error("Account deleted; local profile cleanup will retry: \(error.localizedDescription)")
            } else {
                logger.error("Account deletion failed: \(error.localizedDescription)")
                deleteAccountError = AccountErrorCopy.deletionFailed(error.localizedDescription)
            }
        }
    }

    /// GDPR: Download all user data as JSON and present a share sheet.
    private func performDataExport() async {
        isExportingData = true
        exportError = nil

        do {
            guard let proClient = SyncClientFactory.accountClient(wired: podcastManager.currentSyncClient, profile: profile) else {
                exportError = AccountErrorCopy.notConnected
                isExportingData = false
                return
            }

            let data = try await proClient.exportAccountData()

            // Write to a temp file for the share sheet
            let filename = "yourpods-export-\(ISO8601DateFormatter().string(from: Date()).prefix(10)).json"
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: tempURL)
            exportFileURL = tempURL
        } catch {
            exportError = AccountErrorCopy.exportFailed(error.localizedDescription)
        }

        isExportingData = false
    }

    @ViewBuilder
    private var serverAndCredentialsSections: some View {
        Section {
            TextField("Server URL", text: $serverUrl, prompt: Text("https://cloud.example.com"))
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

            if isInsecure {
                VStack(alignment: .leading, spacing: 6) {
                    Label {
                        Text("This URL uses HTTP. Your credentials and data will be sent unencrypted. We recommend using HTTPS for security.")
                            .font(.caption)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                    .accessibilityLabel("Security warning: This URL uses HTTP. Your credentials and data will be sent unencrypted. We recommend using HTTPS for security.")

                    if let suggested = URLSanitizer.suggestedHTTPSURL(serverUrl) {
                        Button {
                            serverUrl = suggested
                        } label: {
                            Label("Switch to HTTPS", systemImage: "lock.shield")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.bordered)
                        .tint(.blue)
                        .controlSize(.small)
                        .accessibilityHint("Replaces http with https in the server URL")
                    }
                }
            }
        } header: {
            Text("Server")
        }

        Section("Credentials") {
            TextField("Username", text: $username)
                #if os(iOS)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

            if profile.resolvedAuthMethod == .loginFlow {
                HStack {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text("Authenticated via Login Flow")
                        .foregroundStyle(.secondary)
                }

                Button {
                    startReAuthentication()
                } label: {
                    Label("Re-authenticate with Nextcloud", systemImage: "arrow.triangle.2.circlepath")
                }
            } else {
                RevealableSecureField(label: "Password", text: $password)
                    .textContentType(.password)

                Toggle("Save Password", isOn: $savePassword)
            }
        }

        if isProProfile {
            Section {
                TextField("Sync Profile Name", text: $proProfileName)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .onChange(of: proProfileName) { _, _ in
                        // Clear as soon as they start fixing it — an error that
                        // outlives the text it described reads as a broken field.
                        proProfileNameError = nil
                    }

                if let proProfileNameError {
                    // No `.accessibilityLabel(proProfileNameError)`: `Label`
                    // already speaks its title, and passing a String variable to
                    // that modifier binds the @_disfavoredOverload that skips
                    // localization — which LocalizationAccessibilityGuardTests
                    // rejects, correctly.
                    Label(proProfileNameError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Sync Profile")
            } footer: {
                Text("Devices sharing the same profile name sync subscriptions, settings, and groups together. Change this to join or create a different profile.")
            }
        } else {
            Section {
                TextField("Device ID", text: $deviceId)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()

                Text("Identifies this device to the sync server. Change only if you need to match an existing device name on the server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Device")
            }
        }
    }

    @ViewBuilder
    private var gdprExportSection: some View {
        Section {
            Button {
                Task { await performDataExport() }
            } label: {
                HStack {
                    Label("Export My Data", systemImage: "square.and.arrow.up")
                    Spacer()
                    if isExportingData {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(isExportingData)
            .accessibilityLabel("Export My Data")
            .accessibilityHint("Downloads all your synced data as a JSON file")

            if let error = exportError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.caption)
            }
        } header: {
            Text("Data & Privacy")
        } footer: {
            Text("Download a copy of all your synced data (subscriptions, playback history, settings) as a JSON file.")
        }
    }

    private func saveChanges() async {
        // For Pro profiles, check if the sync profile name changed — show fork alert first
        if isProProfile {
            let trimmed = proProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
            let newName = trimmed.isEmpty ? "yourpodssync" : trimmed
            if newName != profile.proProfileName {
                // Refuse before anything is written: the name becomes a server
                // partition key, and two endpoints keyed on it are full
                // replaces.
                //
                // Scoped to a name the user is INTRODUCING, deliberately. This
                // sheet's Save also writes the server URL, the username and the
                // Keychain password, so refusing an unchanged name would lock
                // the whole sheet for whoever already has one — including
                // `team#2`, which every version of the wire has carried
                // correctly because `#` was always percent-encoded to `%23`.
                // Their existing name is grandfathered; they simply cannot type
                // a new one that breaks.
                if let rejection = SyncProfileNameRule.rejectionMessage(for: newName) {
                    Logger(subsystem: "com.yourpods", category: "ProfileUI").error(
                        "Sync Profile Name rejected — contains \(SyncProfileNameRule.offendingCharacters(in: newName).map(String.init).joined(separator: " "), privacy: .public), which would not survive the ?profileName= round trip"
                    )
                    proProfileNameError = rejection
                    return
                }
                proProfileNameError = nil
                pendingProProfileName = newName
                showForkAlert = true
                return  // Wait for alert response before saving
            }
            proProfileNameError = nil
        }
        await commitSave()
    }

    /// Forks the Pro profile on the server (if possible) then commits the save.
    ///
    /// The fork stays best-effort for server failures. Cancellation or a failed local
    /// retirement leaves the saved binding unchanged; success is acknowledged only after publication. What it may NOT do is
    /// report every failure as the benign duplicate-destination case — for the
    /// life of the feature the client sent key names the server does not read,
    /// so every call came back 400 and was logged at `warning` exactly like a
    /// 409, which is why a 100%-failure endpoint went unnoticed.
    private func forkAndSave() async {
        if let proClient = podcastManager.currentSyncClient as? YourPodsProClient {
            isForkingProfile = true
            do {
                try await proClient.forkProfile(from: profile.proProfileName, to: pendingProProfileName)
            } catch {
                let logger = Logger(subsystem: "com.yourpods", category: "ProfileUI")
                switch ProfileForkFailure(error) {
                case .destinationAlreadyExists:
                    // 409 — the destination profile already exists server-side, and
                    // store.ForkProfile rolled back without touching it. Switching to
                    // it is exactly what the user asked for.
                    logger.warning("forkProfile: '\(pendingProProfileName)' already exists on the server — switching to it, its existing settings are kept")
                case .cancelled:
                    // Nothing failed — the request was cut short (a system-cancelled
                    // URLSession task, or a cancelled surrounding Task). Logging this
                    // at .error would be this bug in reverse: a benign event dressed
                    // up as a failure that never happened.
                    logger.debug("forkProfile cancelled before it completed — rename not committed")
                    isForkingProfile = false
                    return
                case .unexpected(let reason):
                    // Anything else: the rename still commits (so the user isn't
                    // stuck), but the new profile was NOT seeded from the old one.
                    logger.error("forkProfile FAILED (\(reason, privacy: .public)) — continuing the rename, but '\(pendingProProfileName)' was NOT copied from '\(profile.proProfileName)': its settings and per-podcast overrides stay with the old name until this device pushes its own")
                }
            }
            isForkingProfile = false
        }
        proProfileName = pendingProProfileName
        await commitSave()
    }

    private func commitSave() async {
        guard var candidate = profiles.first(where: { $0.id == profile.id }) else { return }
        candidate.name = profileName
        if isProProfile {
            let trimmed = proProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
            candidate.proProfileName = trimmed.isEmpty ? "yourpodssync" : trimmed
            candidate.deviceId = candidate.proProfileName
        } else { candidate.deviceId = deviceId.isEmpty ? "yourpods-ios" : deviceId }
        if !profile.isLocal { candidate.baseUrl = serverUrl; candidate.username = username }
        do {
            try await onCommit(candidate, savePassword ? password : nil)
            withAnimation { showSavedConfirmation = true }
            try await Task.sleep(nanoseconds: 800_000_000)
            dismiss()
        } catch { logProfileFailure(error) }
    }
    
    // MARK: - Login Flow Re-authentication
    
    private func startReAuthentication() {
        let sanitized = URLSanitizer.sanitize(serverUrl)
        loginCoordinator.startLoginFlow(serverURL: sanitized)
    }
}

// MARK: - The Apple-billing warning of Delete My Account

extension AccountDeletionWarning {
    /// The line inside the Delete My Account confirmation, in the contract's words. `locale` is for tests.
    func message(locale: Locale = .current) -> LocalizedStringResource {
        switch self {
        case .ultra:
            LocalizedStringResource("account.delete.warning.appStoreUltra",
                                    defaultValue: "Your Ultra subscription is billed by Apple and will keep renewing. Cancel it in the App Store first.",
                                    locale: locale,
                                    comment: "Warning inside the Delete My Account confirmation (Edit Profile, Danger Zone), shown only when the account's YourPods Ultra subscription is billed by Apple through the App Store. Deleting the account does not cancel it, so the listener must cancel it in the App Store before deleting. Two short sentences. 'Ultra', 'Apple' and 'App Store' are names: keep them as written. 'Subscription' is the paid plan, not following a podcast. Never say it expires.")
        case .pro:
            LocalizedStringResource("account.delete.warning.appStorePro",
                                    defaultValue: "Your Pro subscription is billed by Apple and will keep renewing. Cancel it in the App Store first.",
                                    locale: locale,
                                    comment: "Warning inside the Delete My Account confirmation (Edit Profile, Danger Zone), shown only when the account's YourPods Pro subscription is billed by Apple through the App Store. Deleting the account does not cancel it, so the listener must cancel it in the App Store before deleting. Two short sentences. 'Pro', 'Apple' and 'App Store' are names: keep them as written. 'Subscription' is the paid plan, not following a podcast. Never say it expires.")
        }
    }
}
