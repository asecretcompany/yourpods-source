import os
import SwiftUI

/// What the Settings section of the YourPods Ultra account shows: its email, and either the mode in
/// effect (whether it needs a sign-in, what the listener's library stays with) or the offer to use the account for Ultra only.
struct UltraAccountSectionValues: Equatable {
    enum Kind: Equatable {
        /// The mode is in effect.
        case ultraOnly(needsSignIn: Bool, currentSync: UltraChoiceOffer.CurrentSync)
        /// The account could be used for Ultra only (`UltraAccountSettingsState.canUseForUltraOnly`).
        case offered(yourPodsIsActive: Bool)

        /// The two kinds draw different rows; within a kind, the rows follow the values.
        func isSameShape(as other: Kind) -> Bool {
            switch (self, other) {
            case (.ultraOnly, .ultraOnly), (.offered, .offered): true
            default: false
            }
        }
    }
    let email: String
    let kind: Kind

    init(email: String, kind: Kind) {
        self.email = email
        self.kind = kind
    }

    /// The values a Settings state draws, or nil for `.hidden`.
    init?(_ state: UltraAccountSettingsState) {
        switch state {
        case .hidden: return nil
        case .ultraOnly(let email, let needsSignIn, let currentSync):
            self.init(email: email, kind: .ultraOnly(needsSignIn: needsSignIn, currentSync: currentSync))
        case .canUseForUltraOnly(let email, let yourPodsIsActive):
            self.init(email: email, kind: .offered(yourPodsIsActive: yourPodsIsActive))
        }
    }
}

/// When the Settings section draws, and from what. Pure, so it is tested without SwiftUI; the section asks `values` and nothing else.
enum UltraAccountSectionPolicy {
    /// The coordinator's state as the section draws it. With no active profile `settingsState` still offers a saved, inactive account,
    /// but the coordinator has no choice to open for it (`choiceProfileID` is nil): that row would do nothing, so it is not drawn.
    static func drawable(_ state: UltraAccountSettingsState?, choiceProfileID: String?) -> UltraAccountSettingsState? {
        if case .canUseForUltraOnly(_, yourPodsIsActive: false)? = state, choiceProfileID == nil { return .hidden }
        return state
    }

    /// The live values; but while one of the section's sheets is up, the values it last drew whenever the live ones are gone or have
    /// another shape.
    ///
    /// The section's own sheets change what it is drawn from: a move clears the mode while its sheet shows the moved notice, a Keep or
    /// the confirmation sets it, and a sign-in hides the sign-in row. Removing the section, or swapping its rows for the other kind's,
    /// would tear down the sheet it hosts (the hazard `UltraOfferRowPolicy` documents), so it keeps its shape, as last drawn, until the
    /// sheet is gone. Within one shape the live values win (the sign-in row goes once the account is signed in).
    static func values(live: UltraAccountSettingsState?, lastDrawn: UltraAccountSectionValues?,
                       sheetPresented: Bool) -> UltraAccountSectionValues? {
        let now = live.flatMap(UltraAccountSectionValues.init)
        guard sheetPresented, let lastDrawn else { return now }
        guard let now, now.kind.isSameShape(as: lastDrawn.kind) else { return lastDrawn }
        return now
    }
}

extension UltraChoiceCopy {
    /// The one-line Ultra-only note for the listener's sync: their server's host, or this device.
    static func note(for sync: UltraChoiceOffer.CurrentSync, device: SyncChoiceDevice) -> LocalizedStringResource {
        switch sync {
        case .server(let host): noteServer(host: host)
        case .vault: noteVault(device)
        }
    }
}

/// The Ultra-only note and its "Learn more", on the Ultra page and under the Settings section. Two elements for VoiceOver:
/// the note, then the button, whose spoken name says what it opens because it is heard without the note. The host presents the
/// explanation: a sheet inside a section footer is unreliable, so the note only asks for it.
struct UltraOnlyNote: View {
    let note: LocalizedStringResource
    let onLearnMore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(note)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onLearnMore) {
                Text(UltraChoiceCopy.noteLearnMore)
            }
            // Inside a list row a bordered-less button keeps the row from becoming one big tap target.
            .buttonStyle(.borderless)
            .accessibilityLabel(String(localized: UltraChoiceCopy.noteLearnMoreAccessibility))
        }
    }
}

/// The Settings section of the YourPods Ultra account. Drawn while the mode is in effect (R1: `.ultraOnly`
/// whenever it is) or while the account can be used for Ultra only (`.canUseForUltraOnly`, offered only when its own session said
/// Ultra), and kept while one of its sheets is up (`UltraAccountSectionPolicy`). Nothing in it sets the mode: every change goes through
/// a sheet the listener confirms, and dismissing a sheet changes nothing.
///
/// In the mode: the account (its email with "Used for Ultra only" under it, one element), "Sign in again to use Ultra" only while the
/// session is gone (then the Ultra tab is already gone too, and this is where the listener finds out why), and "Move my library to
/// YourPods", which opens the choice with Move picked. The footer is the note and its Learn more.
///
/// Offered: the account and "Use YourPods for Ultra only", whose footer says what it means. With YourPods the active sync it opens the
/// confirmation (`UltraUseForUltraOnlySheet`); with YourPods saved but inactive it opens the choice (`UltraModeSheet`, where Move reads
/// "Switch back to YourPods sync").
///
/// Every sheet hangs on the account row, which is always drawn first while the section is: presentation modifiers on a Section, or on
/// a row that may vanish, are unreliable. A Mac sheet inherits no environment, so the choice and the confirmation are handed
/// `PlayerManager` and `EntitlementStore` (`MacSheetEnvironmentSweepTests`); the sign-in form and the explanation read none.
struct UltraAccountSettingsSection: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(SettingsManager.self) private var settings
    @State private var sheet: SectionSheet?
    @State private var lastDrawn: UltraAccountSectionValues?

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// What the section's one sheet shows.
    private enum SectionSheet: Identifiable {
        case signIn(UltraSignInAgainModel)
        case move(profileID: String)
        case choice(profileID: String)
        case useForUltraOnly
        case explanation(UltraChoiceOffer.CurrentSync)

        var id: String {
            switch self {
            case .signIn(let model): "signIn-\(ObjectIdentifier(model).hashValue)"
            case .move(let profileID): "move-\(profileID)"
            case .choice(let profileID): "choice-\(profileID)"
            case .useForUltraOnly: "useForUltraOnly"
            case .explanation: "explanation"
            }
        }
    }

    var body: some View {
        let coordinator = playerManager.ultraMode
        let live = UltraAccountSectionPolicy.drawable(coordinator?.settingsState, choiceProfileID: coordinator?.choiceProfileID)
        let values = UltraAccountSectionPolicy.values(live: live, lastDrawn: lastDrawn, sheetPresented: sheet != nil)
        Group {
            if let values {
                Section {
                    accountRow(values)
                    switch values.kind {
                    case .ultraOnly(let needsSignIn, _):
                        if needsSignIn {
                            Button { openSignIn(values) } label: {
                                Text(UltraChoiceCopy.signInAgain)
                            }
                        }
                        Button { openMove(values) } label: {
                            Text(UltraChoiceCopy.accountMove)
                        }
                    case .offered(let yourPodsIsActive):
                        Button { openUseForUltraOnly(values, yourPodsIsActive: yourPodsIsActive) } label: {
                            Text(UltraChoiceCopy.useForUltraOnly)
                        }
                    }
                } header: {
                    Text(UltraChoiceCopy.accountHeader)
                } footer: {
                    switch values.kind {
                    case .ultraOnly(_, let currentSync):
                        UltraOnlyNote(note: UltraChoiceCopy.note(for: currentSync, device: SyncChoiceDevice.current)) {
                            present(.explanation(currentSync), drawn: values)
                        }
                    case .offered:
                        Text(UltraChoiceCopy.useForUltraOnlyFooter)
                    }
                }
            }
        }
        // Remembers what was drawn, so a sheet that changes the mode under itself keeps the section, and the shape, it hangs on.
        .onChange(of: values, initial: true) { _, now in
            if let now { lastDrawn = now }
        }
    }

    /// The account: its email, with the status under it while the mode is in effect; one element for VoiceOver. The section's sheets
    /// hang here.
    private func accountRow(_ values: UltraAccountSectionValues) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: values.email)
            if case .ultraOnly = values.kind {
                Text(UltraChoiceCopy.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .sheet(item: $sheet) { item in
            switch item {
            case .signIn(let model):
                UltraSignInAgainSheet(model: model) { sheet = nil }
            case .move(let profileID):
                UltraModeSheet(profileID: profileID, initialSelection: .move) { sheet = nil }
                    .environment(playerManager)
                    .environment(entitlements)
            case .choice(let profileID):
                UltraModeSheet(profileID: profileID) { sheet = nil }
                    .environment(playerManager)
                    .environment(entitlements)
            case .useForUltraOnly:
                UltraUseForUltraOnlySheet { sheet = nil }
                    .environment(playerManager)
                    .environment(entitlements)
            case .explanation(let currentSync):
                UltraOnlyExplanationSheet(currentSync: currentSync)
            }
        }
    }

    /// "Use YourPods for Ultra only". With YourPods the sync, the confirmation that picks the sync to go back to; with YourPods saved but
    /// inactive, the choice, for the profile the coordinator offers it for (none with no active profile: then nothing opens).
    private func openUseForUltraOnly(_ values: UltraAccountSectionValues, yourPodsIsActive: Bool) {
        if yourPodsIsActive {
            present(.useForUltraOnly, drawn: values)
            return
        }
        guard let profileID = playerManager.ultraMode?.choiceProfileID else {
            Self.logger.info("⟦ULTRA⟧ Settings: Use for Ultra only ignored, no choice is offered for the saved account")
            return
        }
        present(.choice(profileID: profileID), drawn: values)
    }

    private func openSignIn(_ values: UltraAccountSectionValues) {
        guard let coordinator = playerManager.ultraMode else {
            Self.logger.info("⟦ULTRA⟧ Settings: sign in again ignored, no coordinator")
            return
        }
        present(.signIn(UltraSignInAgainModel(coordinator: coordinator, onSignedIn: { sheet = nil })), drawn: values)
    }

    private func openMove(_ values: UltraAccountSectionValues) {
        guard let profileID = settings.ultraOnlyProfileID else {
            Self.logger.info("⟦ULTRA⟧ Settings: move ignored, the mode names no profile")
            return
        }
        present(.move(profileID: profileID), drawn: values)
    }

    /// Presents `item`, remembering what the section drew when it was opened: the section outlives a change its own sheet makes even if
    /// the live values were never observed (the `onChange` above keeps them current while the sheet is up).
    private func present(_ item: SectionSheet, drawn values: UltraAccountSectionValues) {
        lastDrawn = values
        sheet = item
    }
}

/// The sign-in form in its own sheet, as Settings and the plan row present it: a stack for its title and a Cancel that closes it.
struct UltraSignInAgainSheet: View {
    let model: UltraSignInAgainModel
    let onCancel: @MainActor () -> Void

    var body: some View {
        NavigationStack {
            UltraSignInAgainForm(email: model.email, password: Binding(get: { model.password }, set: { model.password = $0 }),
                                 errorMessage: model.errorMessage, isWorking: model.isWorking,
                                 onSubmit: { Task { await model.submit() } })
                .ultraCloseButton("Cancel", systemImage: "xmark", semantic: .cancel, isDisabled: model.isWorking, action: onCancel)
        }
        .interactiveDismissDisabled(model.isWorking)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
    }
}
