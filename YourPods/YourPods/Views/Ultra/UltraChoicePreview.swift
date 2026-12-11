#if DEBUG
import SwiftUI

/// DEBUG builds only: the simulator seam for the Ultra choice screen. Launched with `-ultraChoicePreview <state>`, the app
/// draws the screen over its root from a canned offer: nothing is read from the coordinator, the profiles or the entitlement store, and
/// every action is a no-op, so the simulator's real data and Ultra-only mode are never touched. Nothing else presents the screen yet.
///
/// Three more arguments serve screenshots with no taps: `-ultraChoicePreviewScrollToBottom` opens the screen scrolled to its bottom (the
/// largest text sizes push Continue below the first screen), `-ultraChoicePreviewScrollAnchor <0...1>` opens it at a point of its content, and
/// `-ultraChoicePreviewShowsExplanation` opens the explanation sheet.
enum UltraChoicePreview {
    /// The states the seam can show, named as on the command line: (a) `keep`, (b) `locked`, (c) `vault`, (d) `onlyMove`, (e) `working`,
    /// (f) `failed`, the notice after a move from a server, `moved`, and the sign-in-again form a move opens for a signed-out Ultra-only
    /// account, `signIn` (a lost session cannot be made on the simulator without removing the profile).
    enum Scenario: String, CaseIterable {
        case keep, locked, vault, onlyMove, working, failed, moved, signIn
    }

    /// The canned listener's server.
    static let host = "cloud.example.com"

    /// The state named after `-ultraChoicePreview`, or nil when there is none or it is not one of `Scenario`.
    static func scenario(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Scenario? {
        guard let flag = arguments.firstIndex(of: "-ultraChoicePreview"), arguments.indices.contains(flag + 1) else { return nil }
        return Scenario(rawValue: arguments[flag + 1])
    }

    /// Whether the screen opens scrolled to its bottom (`-ultraChoicePreviewScrollToBottom`).
    static func scrollsToBottom(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        arguments.contains("-ultraChoicePreviewScrollToBottom")
    }

    /// A point of the content, from 0 (top) to 1 (bottom), to open the screen at (`-ultraChoicePreviewScrollAnchor <value>`): the
    /// largest text sizes put the Sync Unlock warning mid-scroll, where neither the top nor the bottom shows it.
    static func scrollAnchor(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Double? {
        guard let flag = arguments.firstIndex(of: "-ultraChoicePreviewScrollAnchor"), arguments.indices.contains(flag + 1) else { return nil }
        return Double(arguments[flag + 1]).flatMap { (0...1).contains($0) ? $0 : nil }
    }

    /// Whether the explanation sheet opens over the screen (`-ultraChoicePreviewShowsExplanation`).
    static func showsExplanation(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        arguments.contains("-ultraChoicePreviewShowsExplanation")
    }

    /// The canned offer of `scenario`, or nil for the moved notice, which has none. The sign-in form sits where the choice is, so it has one.
    static func offer(for scenario: Scenario) -> UltraChoiceOffer? {
        let server = UltraChoiceOffer.CurrentSync.server(host: host)
        func offer(_ sync: UltraChoiceOffer.CurrentSync, keepAllowed: Bool = true, needsUnlock: Bool = false) -> UltraChoiceOffer {
            UltraChoiceOffer(email: "preview@example.invalid", currentSync: sync, move: .migrate, keepAllowed: keepAllowed,
                             keepNeedsSyncUnlock: needsUnlock, moveIsSwitchBack: false,
                             preselected: !keepAllowed || sync == .vault ? .move : .keep, dismissalKeeps: false)
        }
        switch scenario {
        case .keep, .working, .failed, .signIn: return offer(server)
        case .locked: return offer(server, needsUnlock: true)
        case .vault: return offer(.vault)
        case .onlyMove: return offer(.server(host: "sync.yourpods.app"), keepAllowed: false)
        case .moved: return nil
        }
    }

    /// Applied at the app root, inside its environment chain: with `-ultraChoicePreview`, draws the named state over the root (an
    /// overlay, not a presentation, so it needs no environment on any platform). Without the argument it does nothing.
    struct Host: ViewModifier {
        func body(content: Content) -> some View {
            content.overlay {
                if let scenario = UltraChoicePreview.scenario() { Cover(scenario: scenario) }
            }
        }
    }

    /// One canned state on an opaque background, in a navigation stack as the sheet has.
    private struct Cover: View {
        let scenario: Scenario
        @State private var selection: UltraChoice
        @State private var showsExplanation = UltraChoicePreview.showsExplanation()
        @State private var password = ""

        init(scenario: Scenario) {
            self.scenario = scenario
            // The call states, and the sign-in a move opens, are about a move; the others start where the real sheet would.
            _selection = State(initialValue: scenario == .working || scenario == .failed || scenario == .signIn
                               ? .move : UltraChoicePreview.offer(for: scenario)?.preselected ?? .keep)
        }

        /// Where the scroll view opens: the bottom, a point named on the command line, or the top.
        private var scrollAnchor: UnitPoint? {
            if UltraChoicePreview.scrollsToBottom() { return .bottom }
            return UltraChoicePreview.scrollAnchor().map { UnitPoint(x: 0.5, y: $0) }
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let offer = UltraChoicePreview.offer(for: scenario) {
                        Group {
                            if scenario == .signIn {
                                UltraSignInAgainForm(email: offer.email, password: $password, errorMessage: nil, isWorking: false,
                                                     onSubmit: {})
                            } else {
                                UltraChoiceScreen(
                                    offer: offer, selection: $selection, isWorking: scenario == .working,
                                    errorMessage: scenario == .failed ? String(localized: UltraChoiceCopy.moveFailed) : nil,
                                    onContinue: { _ in }, onUnlockSync: {})
                            }
                        }
                        // As the real sheet: a close button over the choice and the form, disabled while a call runs, none over the notice.
                        .ultraCloseButton("Not Now", systemImage: "xmark", semantic: .cancel, isDisabled: scenario == .working) {}
                    } else {
                        UltraMovedNotice(host: UltraChoicePreview.host, onDone: {})
                    }
                }
            }
            .background(.background)
            .defaultScrollAnchor(scrollAnchor)
            .sheet(isPresented: $showsExplanation) {
                UltraOnlyExplanationSheet(currentSync: UltraChoicePreview.offer(for: scenario)?.currentSync
                                          ?? .server(host: UltraChoicePreview.host))
            }
        }
    }
}
#endif
