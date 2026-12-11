import SwiftUI
import os

/// The note above the Ultra example card on a showcase episode's page while the "Get started" card is on: it tells the listener this podcast is only an example, and gives one way on. The sheet decides when to draw it and what
/// Add My Shows does; the note holds no store and sends nothing.
///
/// The button is the existing Ultra offer when the listener has no Ultra and Settings' Ultra row would show (`button(…)`), and Add My
/// Shows otherwise. The offer opens `UltraOfferSheet` as Settings' row does, and its "Don't show again" hides the offer the same way.
/// The note adds no price text: the offer sheet says what it says.
///
/// `UltraOfferModel` and `SubscriptionManager` are read as optionals, because a macOS sheet inherits no environment and a required
/// read of a missing object traps there: without the model the note offers Add My Shows, and the offer sheet gets the model by hand.
///
/// VoiceOver reads the title (a header) and the sentence as one element, then the button as an element of its own. System semantic
/// colours only; nothing animates.
struct GetStartedExampleNote: View {
    /// What the note's button does.
    enum NoteAction: Equatable { case addMyShows, ultraOffer }

    /// Ultra: Add My Shows. No Ultra: the existing Ultra offer when its row policy shows it, else Add My Shows.
    static func button(hasUltra: Bool, offerState: UltraOfferState?, offerDismissed: Bool, accountHasPro: Bool) -> NoteAction {
        guard !hasUltra, let offerState,
              UltraOfferRowPolicy.showsRow(state: offerState, dismissed: offerDismissed, accountHasPro: accountHasPro) else {
            return .addMyShows
        }
        return .ultraOffer
    }

    /// The example podcast's listed name; a blank one reads the unnamed sentence.
    let showTitle: String
    /// Whether the account has Ultra.
    let hasUltra: Bool
    /// Add My Shows: the presenter closes the page and opens Add Podcasts.
    let onAddMyShows: () -> Void

    @Environment(SettingsManager.self) private var settings
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?
    @Environment(SubscriptionManager.self) private var subscriptionManager: SubscriptionManager?
    @State private var showSheet = false

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    private var action: NoteAction {
        Self.button(hasUltra: hasUltra, offerState: ultraOfferModel?.state, offerDismissed: settings.ultraOfferDismissed,
                    accountHasPro: subscriptionManager?.isPro ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(GetStartedCopy.exampleNoteTitle)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(GetStartedCopy.exampleNoteBody(showTitle: showTitle))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The title and the sentence are one element; the title keeps its header trait.
            .accessibilityElement(children: .combine)
            actionButton
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.tint.opacity(0.12), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        // The sheet hangs on the note, not on the button: the button turns into Add My Shows when the offer is hidden or bought, and a
        // sheet hung on it would be torn down while the listener is still in it.
        .sheet(isPresented: $showSheet) {
            UltraOfferSheet(onDoNotShowAgain: {
                settings.ultraOfferDismissed = true
                showSheet = false
            })
            // A Mac sheet inherits no environment: without the model the sheet would close at once.
            .environment(ultraOfferModel)
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch action {
        case .addMyShows:
            Button {
                Self.logger.info("⟦GETSTARTED⟧ example note: Add My Shows chosen")
                onAddMyShows()
            } label: {
                Text(GetStartedCopy.addMyShows)
            }
            .buttonStyle(.bordered)
        case .ultraOffer:
            Button {
                Self.logger.info("⟦GETSTARTED⟧ example note: Ultra offer opened")
                showSheet = true
            } label: {
                Text(UltraOfferCopy.rowTitle)
            }
            .buttonStyle(.bordered)
        }
    }
}

/// The note as the episode sheet draws it: one member, a reference to the sheet's `GetStartedExampleNoteInput`. The sheet's body runs
/// on every playback tick and builds this again each time; SwiftUI compares it member by member, finds the same reference and does
/// not run its body, so the note's reads (`ultraOfferDismissed` from `UserDefaults`, the offer model's state, which asks for the
/// active account) stay off the tick. The note observes the input and what it reads itself, so a new title, Ultra turning on,
/// hiding the offer, a purchase, or an offer that loads late redraws it.
///
/// Measured on the iOS 27 SDK (`GetStartedExampleNoteTests`), each of these defeats that comparison, so none is a member here:
/// - a closure, an `@Environment` or an `@State` member, and `.equatable()` does not restore it;
/// - a `String` that is rebuilt on each tick (a title read from the store): equal text in new storage counts as changed;
/// - a `Bool` stored before a reference: the bytes between them are compared too, and differ at random.
struct GetStartedExampleNoteInSheet: View {
    let input: GetStartedExampleNoteInput

    var body: some View {
        GetStartedExampleNote(showTitle: input.showTitle, hasUltra: input.hasUltra, onAddMyShows: { input.addMyShows() })
    }
}

/// What the episode sheet tells `GetStartedExampleNoteInSheet`, held by reference so the note compares equal from one playback tick to
/// the next. The sheet keeps one in `@State`, fills it when the showcase card appears, and writes the title and the account's Ultra
/// only when they change (`.onChange`), so a tick writes nothing.
@MainActor @Observable
final class GetStartedExampleNoteInput {
    var showTitle = ""
    var hasUltra = false
    /// The sheet's Add My Shows.
    @ObservationIgnored var addMyShows: @MainActor () -> Void = {}
}
