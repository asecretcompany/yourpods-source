import SwiftUI

/// The Ultra card on the plan screen: the name and the App Store price, what Ultra adds, the renewal line, then
/// what `content` puts where the button goes, and the Learn more link. It is drawn from plain values and knows no store and no model:
/// `ProPaywallView` decides `content` with `UltraPlanCardPolicy` and never draws the card for `.hidden`.
///
/// For VoiceOver the card is a container whose header is its name, as the Pro card beside it is. Get Ultra speaks the priced label, as
/// the Ultra offer sheet's Subscribe does, and with no account yet its hint says the account comes first. What the card says beyond its
/// fixed text (the confirming lines, and what the last purchase or restore came to) follows the Ultra offer sheet's own rules (`news`).
///
/// While the yearly plan is offered, Get Ultra for an account shows the plan choice above the button, and the header's
/// price, the renewal line and Get Ultra's spoken label follow the plan Get Ultra buys (`yearlyShown`). Otherwise it is the monthly card
/// it always was.
struct UltraPlanCard: View {
    let content: UltraPlanCardContent
    /// The monthly plan's localized price from the store; the app never writes a figure of its own.
    let price: String
    /// The yearly plan's App Store price and saving while the offer model offers the yearly plan, else nil.
    let yearlyPrice: UltraYearlyPrice?
    /// The plan Get Ultra buys while the yearly plan is shown (`UltraOfferModel.planToBuy`).
    let selectedPlan: UltraPlan
    /// A purchase is in flight: Get Ultra waits (the offer model refuses a second purchase too).
    let isBuying: Bool
    /// `UltraOfferModel.confirmingIsOverdue`: the confirming lines say what to do instead.
    let confirmingIsOverdue: Bool
    /// `UltraOfferModel.isSandboxBuild`: an overdue confirmation adds the line about test purchases.
    let isSandboxBuild: Bool
    /// `UltraOfferModel.message`: what the account's last purchase or restore came to.
    let message: UltraOfferModel.Message?
    let onGetUltra: () -> Void
    /// A pick in the plan choice (`UltraOfferModel.select(_:)`).
    let onSelectPlan: (UltraPlan) -> Void
    /// What "Set Up Ultra" does (`.chooseHowToUse`). With nothing to do the card draws the line alone: a button that does nothing is
    /// worse than none.
    var onChooseHowToUse: (() -> Void)?
    /// What "Sign in again to use Ultra" does (`.signInAgain`): opens the sign-in-again form. With nothing to do the card draws the line
    /// alone.
    var onSignInAgain: (() -> Void)? = nil

    /// The check marks share one width that grows with the text, so every point starts at the same edge at every size.
    @ScaledMetric(relativeTo: .subheadline) private var markWidth: CGFloat = 24

    /// What the card says beyond its fixed text, by the Ultra offer sheet's own rules (`UltraOfferContent.news`, which reads
    /// `confirmingLines` and `messageUnderRestore`). Get Ultra is that sheet's offer (Buy), which draws every message, so a failed purchase
    /// shows under the button. While a purchase is being confirmed, the confirming lines, and a message only once overdue and only one
    /// `messageUnderRestore` allows. The other contents say nothing more. The body draws it and VoiceOver hears it, so the two never
    /// differ.
    nonisolated static func news(for content: UltraPlanCardContent, message: UltraOfferModel.Message?, isOverdue: Bool,
                                 isSandboxBuild: Bool) -> UltraOfferNews {
        let state: UltraOfferState
        switch content {
        case .getUltra:
            state = .buy
        case .confirming(let waitingForApproval):
            state = .confirming(waitingForApproval: waitingForApproval)
        case .hidden, .loading, .switchAccount, .chooseHowToUse, .unavailable, .signInAgain:
            return UltraOfferNews()
        }
        return UltraOfferContent.news(for: state, message: message, isOverdue: isOverdue, isSandboxBuild: isSandboxBuild)
    }

    /// The yearly price when the card shows the plan choice: on Get Ultra for an account, whose server answer is in, while the model
    /// offers the yearly plan. Get Ultra before an account exists has no server answer yet and stays monthly, as does every other content.
    nonisolated static func yearlyShown(for content: UltraPlanCardContent, yearlyPrice: UltraYearlyPrice?) -> UltraYearlyPrice? {
        guard content == .getUltra(needsAccount: false) else { return nil }
        return yearlyPrice
    }

    var body: some View {
        TierCard(name: UltraOfferCopy.title, price: UltraOfferCopy.price(subscription.price, plan: subscription.plan)) {
            ForEach(Array(UltraOfferCopy.points.enumerated()), id: \.offset) { _, point in
                Label {
                    Text(point)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .frame(width: markWidth)
                        .accessibilityHidden(true)
                }
                .font(.subheadline)
            }
            if let yearly {
                // The choice waits while Get Ultra does: a pick mid-purchase would relabel Get Ultra while the other plan is bought.
                UltraPlanPicker(monthlyPrice: price, yearly: yearly, selected: subscription.plan, onSelect: onSelectPlan)
                    .disabled(isBuying)
            }
            Text(UltraOfferCopy.renewal(for: subscription.plan))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            UltraAIDisclosure()
            action
            if let shown = news.message {
                Text(shown)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            UltraLearnMoreLink()
        }
        .accessibilityElement(children: .contain)
        // The confirming lines and the message replace or join the button just pressed, away from where VoiceOver is: one announcement
        // per update, by the Ultra offer sheet's rule (`UltraOfferContent.announcement`), so one piece of news never cuts another off.
        .onChange(of: news, initial: true) { old, new in
            let spoken = UltraOfferContent.announcement(from: old, to: new).map { String(localized: $0) }
            guard !spoken.isEmpty else { return }
            AccessibilityNotification.Announcement(spoken.joined(separator: " ")).post()
        }
    }

    /// The yearly price while the card shows the plan choice.
    private var yearly: UltraYearlyPrice? {
        Self.yearlyShown(for: content, yearlyPrice: yearlyPrice)
    }

    /// The plan Get Ultra buys and its price, by the offer sheet's rule: the selected plan while the choice shows, else monthly.
    private var subscription: (plan: UltraPlan, price: String) {
        let chosen = UltraOfferContent.subscribe(price: price, yearlyPrice: yearly, selectedPlan: selectedPlan)
        return (chosen.plan, chosen.price ?? price)
    }

    /// What the card says beyond its fixed text: drawn by the body and spoken by its one announcement.
    private var news: UltraOfferNews {
        Self.news(for: content, message: message, isOverdue: confirmingIsOverdue, isSandboxBuild: isSandboxBuild)
    }

    /// What goes where the button is.
    @ViewBuilder private var action: some View {
        switch content {
        case .hidden:
            EmptyView()
        case .loading:
            // A plain spinner: VoiceOver reads it as "In progress".
            ProgressView()
                .frame(maxWidth: .infinity)
        case .getUltra(let needsAccount):
            getUltraButton(needsAccount: needsAccount)
        case .confirming:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(news.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.subheadline)
        case .unavailable(let notice):
            line(PlanChoiceCopy.notice(notice))
        case .switchAccount:
            line(ProSheetCopy.switchAccount)
        case .chooseHowToUse:
            chooseHowToUseView
        case .signInAgain:
            signInAgainView
        }
    }

    /// The line that says the account is already here, then the button that opens the choice, drawn only when there is a choice to open.
    /// The button's spoken name is its visible one (the catalog's "Set Up Ultra"), set explicitly as the card's other button's is.
    @ViewBuilder private var chooseHowToUseView: some View {
        VStack(alignment: .leading, spacing: 10) {
            line(UltraChoiceCopy.setUpLine)
            if let onChooseHowToUse {
                Button(action: onChooseHowToUse) {
                    Text(UltraChoiceCopy.setUp)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(String(localized: UltraChoiceCopy.setUp))
            }
        }
    }

    /// The Ultra-only account's session is gone: "Sign in again to use Ultra" as a button when the card was given what it does, else as the
    /// line alone. Never a purchase button. The button's spoken name is its visible one, set explicitly as the card's other buttons' are.
    @ViewBuilder private var signInAgainView: some View {
        if let onSignInAgain {
            Button(action: onSignInAgain) {
                Text(UltraChoiceCopy.signInAgain)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel(String(localized: UltraChoiceCopy.signInAgain))
        } else {
            line(UltraChoiceCopy.signInAgain)
        }
    }

    /// Get Ultra. Its spoken label is the priced one, which does not contain the visible "Get Ultra", so Voice Control is given that name
    /// too (as on the YourPods card). With no account yet the hint says the account step comes first; with one there is no hint.
    @ViewBuilder private func getUltraButton(needsAccount: Bool) -> some View {
        let button = Button(action: onGetUltra) {
            HStack {
                Text(PlanChoiceCopy.getUltra).font(.headline)
                if isBuying {
                    // The button is disabled while buying and says what it is; the spinner adds nothing to speak.
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isBuying)
        .accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price: subscription.price, plan: subscription.plan))
        .accessibilityInputLabels([Text(PlanChoiceCopy.getUltra)])
        if needsAccount {
            button.accessibilityHint(String(localized: PlanChoiceCopy.getUltraNeedsAccountHint))
        } else {
            button
        }
    }

    private func line(_ text: LocalizedStringResource) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
