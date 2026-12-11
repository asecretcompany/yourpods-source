import SwiftUI
import os

/// The unlock card of the episode sheet (the web's `UltraUnlockCard`): one of Unlock, Working, Ready, Failed, Unavailable
/// or Not enough allowance, resolved by `UltraCardState.resolve` from what the store has read. It draws nothing while the state is
/// `.hidden`, nor offline or for a disabled store.
///
/// The sheet draws it for an enabled, connected store and keys it on the episode, so the memory kept here (`sawUnready`) starts
/// afresh for each one. Unlock and Try again ask first with a native `.confirmationDialog` that says what share of the allowance is
/// left (from `UltraUnlockFigures`' balance and the store's allowance), unless the listener turned the confirmation off
/// (`ultraInstantUnlock`) or the unlock is known to cost nothing. A confirmation goes when the card changes kind while it is up. While the store is rate limited the control
/// is disabled. A second tap while submitting sends nothing: the card is already in its working state and
/// `UltraStore.unlock` ignores it.
///
/// A showcase podcast on an account with Ultra is a free unlock: `UltraStore.unlockIsFree` says so, the card says
/// "Free" in place of the share, and a press (Try again included) goes straight through with no confirmation, since nothing of the
/// allowance is used. Everything else about the card is as it is for any episode.
///
/// The card never shows the episode's cost, only the share of the allowance that is left. VoiceOver reads the card as one group named by its
/// title, then each line as text; a change to Ready, Failed or Not enough allowance is announced. There is no spinner, nothing
/// animates and nothing here is a timer: the one `TimelineView` re-renders once, when a rate limit ends, because the store's
/// clock-based `isRateLimited` cannot tell a view that its wait is over. The view reads the store only through the optional key and
/// matches no 402 case: it reads `UltraAttempt`.
struct UltraUnlockCard: View {
    let subject: UltraSubject
    let durationSec: Int?
    let feed: UltraFeedInfo?

    @Environment(\.ultraStore) private var ultraStore
    @Environment(SettingsManager.self) private var settings
    /// True from the first time the feed value is present and the episode is not ready. Reset by the sheet's `.id`.
    @State private var sawUnready = false
    /// The figures of the confirmation on screen; nil when none is.
    @State private var confirming: UltraUnlockFigures?

    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    init(subject: UltraSubject, durationSec: Int?, feed: UltraFeedInfo?) {
        self.subject = subject
        self.durationSec = durationSec
        self.feed = feed
    }

    var body: some View {
        if let store = ultraStore, store.isEnabled, store.isConnected {
            let episode = store.episode(for: subject)
            let seen = UltraCardMemory.sawUnready(previous: sawUnready, feed: feed, episode: episode)
            let free = store.unlockIsFree(for: subject)
            let state = UltraCardState.resolve(feed: feed, episode: episode, credits: store.credits, durationSec: durationSec,
                                               sawUnready: seen, attempt: store.attempt(for: subject), free: free)
            card(state, store: store, episode: episode, free: free)
                .focusedSceneValue(\.ultraUnlockCommand, menuCommand(state, store: store, episode: episode))
                // An episode sheet is its own window on the Mac and inherits no focused scene value from the root, so the card that
                // publishes the command also publishes the menu's gate. It is true here: this branch draws only for an enabled store.
                .focusedSceneValue(\.ultraMenuEnabled, true)
                .onChange(of: seen, initial: true) { _, now in
                    if now { sawUnready = true }
                }
                .onChange(of: state) { old, new in
                    if let words = UltraCardCopy.announcement(from: old, to: new) {
                        AccessibilityNotification.Announcement(words).post()
                    }
                    // Another path moved the card (another device, the poll, a refusal) while the dialog was up: it would offer a
                    // spend the card no longer offers, so it goes. A change of figures within the kind keeps it.
                    if confirming != nil, !UltraCardCopy.sameKind(old, new) { confirming = nil }
                }
        }
    }

    // MARK: The card

    @ViewBuilder
    private func card(_ state: UltraCardState, store: UltraStore, episode: UltraEpisodeState?, free: Bool) -> some View {
        if state != .hidden {
            let lines = UltraCardCopy.bodyLines(for: state, allowance: store.credits?.allowance, free: free)
            VStack(alignment: .leading, spacing: 8) {
                // The title is the group's VoiceOver name below, so it is not read twice.
                Text(UltraCardCopy.heading(for: state))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
                ForEach(lines.indices, id: \.self) { index in
                    Text(lines[index])
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                control(for: state, store: store, episode: episode, free: free)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(UltraCardCopy.heading(for: state))
            .confirmationDialog(
                UltraCardCopy.confirmTitle,
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible,
                presenting: confirming
            ) { _ in
                Button(UltraCardCopy.unlock) { unlock(store) }
                Button("Cancel", role: .cancel) {}
            } message: { figures in
                if let message = UltraCardCopy.confirmMessage(figures, allowance: store.credits?.allowance) {
                    Text(message)
                }
            }
        }
    }

    @ViewBuilder
    private func control(for state: UltraCardState, store: UltraStore, episode: UltraEpisodeState?, free: Bool) -> some View {
        switch state {
        case .unlock:
            pressable(UltraCardCopy.unlock, state: state, store: store, episode: episode, free: free)
        case .failed:
            pressable(UltraResultsCopy.tryAgain, state: state, store: store, episode: episode, free: free)
        case .credits:
            // Unlock stays on the card, dimmed: the episode needs more than is left.
            Button(UltraCardCopy.unlock) {}
                .buttonStyle(.bordered)
                .disabled(true)
        case .hidden, .working, .ready, .unavailable:
            EmptyView()
        }
    }

    /// While a rate limit is active the button is built inside a one-shot `TimelineView` that re-renders at the limit's end.
    @ViewBuilder
    private func pressable(_ title: String, state: UltraCardState, store: UltraStore, episode: UltraEpisodeState?, free: Bool) -> some View {
        if let until = store.rateLimitedUntil, until > Date() {
            TimelineView(.explicit([until])) { context in
                pressButton(title, state: state, store: store, episode: episode, rateLimited: until > context.date, free: free)
            }
        } else {
            pressButton(title, state: state, store: store, episode: episode, rateLimited: false, free: free)
        }
    }

    /// The button's hint says what it costs: part of the allowance, or none of it for a free unlock. Two modifiers in an if and an else,
    /// not one ternary, so each argument is a member `LocalizationAccessibilityGuardTests` approves by name.
    @ViewBuilder
    private func pressButton(_ title: String, state: UltraCardState, store: UltraStore, episode: UltraEpisodeState?,
                             rateLimited: Bool, free: Bool) -> some View {
        let button = Button(title) { press(state, store: store, episode: episode) }
            .buttonStyle(.borderedProminent)
            .disabled(rateLimited)
        if free {
            button.accessibilityHint(UltraCardCopy.freeHint)
        } else {
            button.accessibilityHint(UltraCardCopy.cost)
        }
    }

    // MARK: Pressing

    /// The figures a Try again confirms with: a `.failed` state carries none, so they are worked out here, for a free unlock as a cost
    /// of zero on a known length. The press and the Mac menu command both take them from here, so they cannot disagree.
    private func retryFigures(store: UltraStore, episode: UltraEpisodeState?) -> UltraUnlockFigures? {
        guard let credits = store.credits else { return nil }
        return UltraUnlockFigures.resolve(episode: episode, credits: credits, durationSec: durationSec,
                                          free: store.unlockIsFree(for: subject))
    }

    private func press(_ state: UltraCardState, store: UltraStore, episode: UltraEpisodeState?) {
        let retry = retryFigures(store: store, episode: episode)
        switch UltraUnlockAction.decide(state: state, instant: settings.ultraInstantUnlock, rateLimited: store.isRateLimited,
                                        retryFigures: retry) {
        case .unlockNow:
            unlock(store)
        case .confirm(let cost, let lengthKnown, let already, let balance):
            confirming = UltraUnlockFigures(cost: cost, lengthKnown: lengthKnown, already: already, balance: balance)
        case .none:
            Self.log.debug("⟦ULTRA⟧ card: a press did nothing (rate limited, or no control in this state)")
        }
    }

    /// The Episode menu's Unlock with Ultra: the card's own `press`, so the confirmation and `ultraInstantUnlock` apply as for a click.
    /// Nil exactly when a click would do nothing (no control in this state, or the store is rate limited), which dims the menu item.
    private func menuCommand(_ state: UltraCardState, store: UltraStore, episode: UltraEpisodeState?) -> UltraMenuCommand? {
        let retry = retryFigures(store: store, episode: episode)
        guard UltraUnlockAction.decide(state: state, instant: settings.ultraInstantUnlock, rateLimited: store.isRateLimited,
                                       retryFigures: retry) != .none else { return nil }
        return UltraMenuCommand { press(state, store: store, episode: episode) }
    }

    private func unlock(_ store: UltraStore) {
        let subject = subject
        Task { @MainActor in
            await store.unlock(subject)
        }
    }
}
