import SwiftUI

/// What the Ultra choice screen draws, as plain values: the options in order, each with its title and detail
/// lines, and which one is selected. Tested without SwiftUI (`UltraChoiceScreenTests`). Every string comes from `UltraChoiceCopy`, already
/// localized, so the view shows them verbatim and VoiceOver reads the same words.
struct UltraChoiceLayout: Equatable {
    struct Option: Equatable {
        let choice: UltraChoice
        let title: String
        /// The detail lines under the title. The Sync Unlock warning, when there is one, is the last line of the Keep option.
        let lines: [String]
        /// The Keep option opens the explanation of Ultra beside the listener's own sync; the Move option has none.
        let showsWhatThisMeans: Bool
        /// The Keep option carries the Sync Unlock warning, and a button to buy it.
        let showsUnlock: Bool

        /// What VoiceOver reads after the title and the selected value: the detail lines, the warning among them.
        var hint: String { lines.joined(separator: " ") }
    }

    /// What the Continue button shows.
    enum ContinueButton: Equatable {
        case ready
        /// A move or keep failed: the same button, asking again.
        case tryAgain
        /// A call is running. `copying` is whether the library is being copied: only a move copies it, and Keep is one check with the server.
        case working(copying: Bool)
    }

    /// The offered options, the one the listener is expected to take first (`offer.preselected`) on top.
    let options: [Option]
    /// The option drawn as selected: `selection` when it is offered, else the offer's own preselection, else Move.
    let selection: UltraChoice

    /// - Parameters:
    ///   - selection: the listener's pick so far, or nil for the offer's preselection.
    ///   - modeInEffect: the listener is already keeping their sync with this account, so only "Move" is offered: offering "Keep"
    ///     again would offer what they already have.
    static func make(offer: UltraChoiceOffer, selection: UltraChoice?, device: SyncChoiceDevice,
                     modeInEffect: Bool = false) -> UltraChoiceLayout {
        var options = [moveOption(for: offer)]
        if offer.keepAllowed, !modeInEffect {
            let keep = keepOption(for: offer, device: device)
            options = offer.preselected == .move ? options + [keep] : [keep] + options
        }
        let wanted = selection ?? offer.preselected
        return UltraChoiceLayout(options: options, selection: options.contains { $0.choice == wanted } ? wanted : .move)
    }

    /// The Continue button's state: a running call wins over a stale error line. `retries` is false for an error no new try can mend
    /// (the account must be signed in elsewhere first): the button then never says Try Again.
    static func continueButton(isWorking: Bool, hasError: Bool, retries: Bool, selection: UltraChoice) -> ContinueButton {
        if isWorking { return .working(copying: selection == .move) }
        return hasError && retries ? .tryAgain : .ready
    }

    private static func keepOption(for offer: UltraChoiceOffer, device: SyncChoiceDevice) -> Option {
        var lines = [String(localized: UltraChoiceCopy.keepDetail)]
        let title: String
        var warns = false
        switch offer.currentSync {
        case .server(let host):
            title = String(localized: UltraChoiceCopy.keepServer(host: host))
            // The warning names the server it is about: only a listener with a server has one to lose.
            if offer.keepNeedsSyncUnlock {
                lines.append(String(localized: UltraChoiceCopy.needsUnlock(host: host)))
                warns = true
            }
        case .vault:
            title = String(localized: UltraChoiceCopy.keepVault(device))
        }
        return Option(choice: .keep, title: title, lines: lines, showsWhatThisMeans: true, showsUnlock: warns)
    }

    private static func moveOption(for offer: UltraChoiceOffer) -> Option {
        let detail = String(localized: UltraChoiceCopy.moveDetail)
        let lines: [String]
        switch offer.currentSync {
        case .server(let host) where offer.keepAllowed:
            lines = [detail, String(localized: UltraChoiceCopy.moveServerUntouched(host: host))]
        case .server(let host):
            // The listener's server is ours: "Keep" is not offered, and this says why.
            lines = [String(localized: UltraChoiceCopy.onlyMove(host: host)), detail]
        case .vault:
            lines = [detail, String(localized: UltraChoiceCopy.moveVaultWhy)]
        }
        let title = offer.moveIsSwitchBack ? UltraChoiceCopy.moveSwitchBack : UltraChoiceCopy.choiceMove
        return Option(choice: .move, title: String(localized: title), lines: lines, showsWhatThisMeans: false, showsUnlock: false)
    }
}

/// The Ultra choice: keep the listener's own sync and use YourPods for Ultra only, or move the library to
/// YourPods. Presentational: the host owns the selection, the running state and the error, and acts on Continue. Reads no environment
/// and writes nothing, so a Mac sheet needs nothing injected for it.
///
/// The Sync Unlock warning and its button sit inside the Keep option, and only while Keep is offered. At accessibility text sizes
/// everything wraps and scrolls: nothing has a fixed height.
struct UltraChoiceScreen: View {
    let offer: UltraChoiceOffer
    @Binding var selection: UltraChoice
    let isWorking: Bool
    let errorMessage: String?
    /// The listener is already keeping their sync with this account: only "Move" is offered.
    var modeInEffect = false
    /// Continue waits, and the error line offers no new try: the pick needs something this screen cannot do.
    var continueBlocked = false
    /// Continue, with the layout that was drawn when the listener tapped: the host acts on what was on the screen, not on a layout it rebuilds later.
    let onContinue: (UltraChoiceLayout) -> Void
    let onUnlockSync: () -> Void

    @State private var showsExplanation = false

    private var layout: UltraChoiceLayout {
        .make(offer: offer, selection: selection, device: SyncChoiceDevice.current, modeInEffect: modeInEffect)
    }

    var body: some View {
        let layout = layout
        let warning = layout.options.first { $0.showsUnlock }?.lines.last
        ScrollView {
            VStack(spacing: 16) {
                Text(UltraChoiceCopy.choiceTitle)
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 8)
                ForEach(layout.options, id: \.choice) { option in
                    optionGroup(option, isSelected: layout.selection == option.choice)
                }
                if let errorMessage { SyncSetupErrorLine(message: errorMessage) }
                continueButton(for: layout)
                Text(UltraChoiceCopy.choiceFooter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showsExplanation) {
            UltraOnlyExplanationSheet(currentSync: offer.currentSync)
        }
        // The warning is part of Keep's hint, so a listener who arrives on it hears it with the option. When it appears under them
        // (the entitlement was revoked), VoiceOver is told once. When it goes, the Sync Unlock sheet has just announced
        // "Sync unlocked" itself, and a second message would cut that one off.
        .onChange(of: warning) { old, new in
            if old == nil, let new { AccessibilityNotification.Announcement(new).post() }
        }
    }

    /// What VoiceOver calls the Continue button in each state. The spinner of a Keep has no text, so it is still named Continue.
    private static func spokenLabel(for state: UltraChoiceLayout.ContinueButton) -> LocalizedStringResource {
        switch state {
        case .ready, .working(copying: false): UltraChoiceCopy.continueLabel
        case .tryAgain: "Try Again"
        case .working(copying: true): UltraChoiceCopy.working
        }
    }

    /// One option, then the buttons that belong to it, each a separate control for VoiceOver.
    private func optionGroup(_ option: UltraChoiceLayout.Option, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            UltraChoiceOptionButton(option: option, isSelected: isSelected, isEnabled: !isWorking) { selection = option.choice }
            if option.showsUnlock {
                Button(action: onUnlockSync) { Text(UltraChoiceCopy.unlockSync) }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isWorking)
            }
            if option.showsWhatThisMeans {
                Button { showsExplanation = true } label: {
                    // A 44 pt target, as the other controls on the screen.
                    Text(UltraChoiceCopy.whatThisMeans)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .font(.subheadline)
                .disabled(isWorking)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func continueButton(for layout: UltraChoiceLayout) -> some View {
        let state = UltraChoiceLayout.continueButton(isWorking: isWorking, hasError: errorMessage != nil, retries: !continueBlocked,
                                                     selection: layout.selection)
        return Button { onContinue(layout) } label: {
            Group {
                switch state {
                case .ready:
                    Text(UltraChoiceCopy.continueLabel)
                case .tryAgain:
                    Text("Try Again")
                case .working(let copying):
                    HStack(spacing: 8) {
                        ProgressView()
                        if copying { Text(UltraChoiceCopy.working).fixedSize(horizontal: false, vertical: true) }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(isWorking || continueBlocked)
        .accessibilityLabel(String(localized: Self.spokenLabel(for: state)))
        #if os(macOS)
        .keyboardShortcut(.defaultAction)
        #endif
    }
}

/// One selectable option: a single button for VoiceOver. Its label is the title, its value is selected or not selected, its hint is the
/// detail lines. At accessibility text sizes the indicator sits above the text, as `SyncChoiceButton` does.
private struct UltraChoiceOptionButton: View {
    let option: UltraChoiceLayout.Option
    let isSelected: Bool
    let isEnabled: Bool
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var layout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
    }

    var body: some View {
        Button(action: action) {
            layout {
                indicator
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: option.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(option.lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.gray.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(option.title)
        .accessibilityValue(String(localized: isSelected ? UltraChoiceCopy.selected : UltraChoiceCopy.notSelected))
        .accessibilityHint(option.hint)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// The radio mark. It paints the selection, so the trait above is what tells VoiceOver (`SelectionTraitGuardTests`).
    private var indicator: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .accessibilityHidden(true)
    }
}

/// "Ultra beside your own sync": what changes, and what does not, when YourPods is used for Ultra only. Reads no environment
/// and shows what the listener's sync is by `currentSync`.
struct UltraOnlyExplanationSheet: View {
    let currentSync: UltraChoiceOffer.CurrentSync

    @Environment(\.dismiss) private var dismiss

    private var lines: [String] {
        let library = switch currentSync {
        case .server(let host): String(localized: UltraChoiceCopy.explainLibraryServer(host: host))
        case .vault: String(localized: UltraChoiceCopy.explainLibraryVault(SyncChoiceDevice.current))
        }
        return [library] + [UltraChoiceCopy.explainSent, UltraChoiceCopy.explainTwoPlaces, UltraChoiceCopy.explainRemoved,
                            UltraChoiceCopy.explainDeviceOnly, UltraChoiceCopy.explainWeb, UltraChoiceCopy.explainPro]
            .map { String(localized: $0) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(UltraChoiceCopy.explainTitle)
                        .font(.title2.bold())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding()
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .ultraCloseButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }
}

/// The notice after a library moved from a server: this app no longer updates that server. Reads no environment.
struct UltraMovedNotice: View {
    let host: String
    let onDone: () -> Void

    /// The mark scales with the text, as every other size on the screen does.
    @ScaledMetric(relativeTo: .largeTitle) private var markSize: CGFloat = 44

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: markSize))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(UltraChoiceCopy.movedTitle)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(UltraChoiceCopy.movedBody(host: host))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: onDone) {
                    Text("Done")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                #if os(macOS)
                .keyboardShortcut(.defaultAction)
                #endif
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        // The notice replaces the choice inside the same sheet, which VoiceOver does not hear as a new screen.
        .onAppear { AccessibilityNotification.ScreenChanged().post() }
    }
}

extension View {
    /// A sheet's one close button: in the toolbar on iOS, and in a bar above the content on the Mac, whose sheets show no toolbar for
    /// this stack (`SyncSetupScreens`).
    func ultraCloseButton(_ title: LocalizedStringResource, systemImage: String, semantic: AdaptiveToolbarButton.Semantic,
                          isDisabled: Bool = false, action: @escaping @MainActor () -> Void) -> some View {
        #if os(macOS)
        safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Spacer()
                AdaptiveToolbarButton(title, systemImage: systemImage, semantic: semantic, action: action).disabled(isDisabled)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        #else
        toolbar {
            ToolbarItem(placement: .cancellationAction) {
                AdaptiveToolbarButton(title, systemImage: systemImage, semantic: semantic, action: action).disabled(isDisabled)
            }
        }
        #endif
    }
}
