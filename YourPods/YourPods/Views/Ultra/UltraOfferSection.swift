import SwiftUI

/// What the Ultra offer sheet shows, read from the offer model: the model's state, price, flags and message go to
/// `UltraOfferContent`, and Subscribe and Restore call the model. It sells through the model alone: it knows no store and no price of its
/// own.
///
/// The model is read as an optional, because a macOS sheet inherits no environment, and a required read of a missing object traps there.
/// With no model the view draws nothing.
///
/// While the yearly plan is offered the offer shows the plan choice; it opens on yearly every time it appears, because
/// the model keeps one selection for every surface and never resets it itself.
struct UltraOfferSection: View {
    @Environment(UltraOfferModel.self) private var model: UltraOfferModel?
    let onDoNotShowAgain: () -> Void

    var body: some View {
        if let model {
            UltraOfferContent(state: model.state, price: model.displayPrice, yearlyPrice: model.yearlyPrice, selectedPlan: model.planToBuy,
                              isBuying: model.isBuying, isRestoring: model.isRestoring,
                              message: model.message, confirmingIsOverdue: model.confirmingIsOverdue, isSandboxBuild: model.isSandboxBuild,
                              onBuy: { Task { await model.buy() } },
                              onSelectPlan: { model.select($0) },
                              onRestore: { Task { await model.restore() } },
                              onDoNotShowAgain: onDoNotShowAgain)
                .onAppear { model.select(.yearly) }
        }
    }
}

/// The offer drawn from plain values, so it can be rendered and tested without a model. `.buy` is the offer, `.confirming` the wait for
/// the server to confirm a purchase, `.webBilledPro` the line for a Pro that is billed on the web; each of the three opens with the header.
/// `.plan` and `.nothing` draw nothing at all, not even the header, because the sheet closes itself for them.
struct UltraOfferContent: View {
    let state: UltraOfferState
    /// StoreKit's localized price. Nil means no price line and no way to subscribe.
    let price: String?
    /// The yearly plan's App Store price and saving while the yearly plan is offered (`UltraOfferModel.yearlyPrice`), else nil: then the
    /// offer is the monthly one it always was.
    let yearlyPrice: UltraYearlyPrice?
    /// The plan Subscribe buys while the yearly plan is offered (`UltraOfferModel.planToBuy`).
    let selectedPlan: UltraPlan
    let isBuying: Bool
    let isRestoring: Bool
    let message: UltraOfferModel.Message?
    /// "Being confirmed" is overdue (`UltraOfferModel.confirmingIsOverdue`): the confirming arm says what to do and offers Restore.
    let confirmingIsOverdue: Bool
    /// A development or TestFlight build (`UltraOfferModel.isSandboxBuild`): an overdue confirmation adds the line about test purchases.
    let isSandboxBuild: Bool
    let onBuy: () -> Void
    let onSelectPlan: (UltraPlan) -> Void
    let onRestore: () -> Void
    let onDoNotShowAgain: () -> Void

    /// The check marks are `.title3`, so their column grows with them and is shared by every point: one width keeps the lines aligned,
    /// and a literal width would let a large mark overflow into its line at the largest Dynamic Type size.
    @ScaledMetric(relativeTo: .title3) private var markWidth: CGFloat = 28

    /// Subscribe needs a price, and waits while a purchase or a restore is in flight (the model refuses a second purchase too).
    nonisolated static func subscribeIsEnabled(price: String?, isBuying: Bool, isRestoring: Bool) -> Bool {
        price != nil && !isBuying && !isRestoring
    }

    /// The plan choice waits while a purchase or a restore is in flight, as Subscribe does: a pick then would change the renewal line and
    /// Subscribe's spoken label while the other plan is being bought.
    nonisolated static func pickerIsEnabled(isBuying: Bool, isRestoring: Bool) -> Bool {
        !isBuying && !isRestoring
    }

    /// The plan Subscribe buys and the price its spoken label names: the selected plan while the yearly plan is offered (a yearly price
    /// and a monthly one to choose between), otherwise monthly at `price`, whatever was selected. Shared with the Choose Pro or Ultra card.
    nonisolated static func subscribe(price: String?, yearlyPrice: UltraYearlyPrice?,
                                      selectedPlan: UltraPlan) -> (plan: UltraPlan, price: String?) {
        guard let yearlyPrice, price != nil, selectedPlan == .yearly else { return (.monthly, price) }
        return (.yearly, yearlyPrice.display)
    }

    /// Restore waits while a restore or a purchase is in flight.
    nonisolated static func restoreIsEnabled(isBuying: Bool, isRestoring: Bool) -> Bool {
        !isBuying && !isRestoring
    }

    /// What the confirming arm says, in order, as one announced notice. Ask to Buy waits for approval, whatever else holds. Otherwise the
    /// purchase is being confirmed, or, once that is overdue, the listener is told what to do; a development or TestFlight build adds why a
    /// test purchase may never unlock Ultra.
    nonisolated static func confirmingLines(waitingForApproval: Bool, isOverdue: Bool, isSandboxBuild: Bool) -> [LocalizedStringResource] {
        if waitingForApproval { return [UltraOfferCopy.waitingForApproval] }
        guard isOverdue else { return [UltraOfferCopy.confirming] }
        return [UltraOfferCopy.confirmingOverdue] + (isSandboxBuild ? [UltraOfferCopy.confirmingSandbox] : [])
    }

    /// While a purchase is being confirmed, Restore Purchases is offered only once that is overdue, so the listener has something to do;
    /// never for Ask to Buy. It is the offer's own control (`restoreControls`), enabled by `restoreIsEnabled`, with the message under it.
    nonisolated static func offersRestoreWhileConfirming(waitingForApproval: Bool, isOverdue: Bool) -> Bool {
        !waitingForApproval && isOverdue
    }

    /// The message drawn under Restore, where Restore is drawn. The offer (Buy) draws every message. The overdue confirming arm draws only
    /// what a restore came to: a purchase's failure text points at a Subscribe that arm does not have, and promises Ultra "shortly" beside
    /// "taking longer than expected". Every other state draws none.
    nonisolated static func messageUnderRestore(for state: UltraOfferState, message: UltraOfferModel.Message?,
                                                isOverdue: Bool) -> UltraOfferModel.Message? {
        if state == .buy { return message }
        guard case .confirming(let approval) = state, offersRestoreWhileConfirming(waitingForApproval: approval, isOverdue: isOverdue) else {
            return nil
        }
        switch message {
        case .otherAccount?, .restoreFailed?, .nothingToRestore?: return message
        case .purchaseFailed?, nil: return nil
        }
    }

    /// What the offer says beyond its fixed text, by state: the confirming arm's lines (`confirmingLines`) and the message under Restore
    /// (`messageUnderRestore`). The body draws it and VoiceOver hears it, so the two never differ.
    nonisolated static func news(for state: UltraOfferState, message: UltraOfferModel.Message?, isOverdue: Bool,
                                 isSandboxBuild: Bool) -> UltraOfferNews {
        var lines: [LocalizedStringResource] = []
        if case .confirming(let waitingForApproval) = state {
            lines = Self.confirmingLines(waitingForApproval: waitingForApproval, isOverdue: isOverdue, isSandboxBuild: isSandboxBuild)
        }
        let shown = messageUnderRestore(for: state, message: message, isOverdue: isOverdue)
        return UltraOfferNews(lines: lines, message: shown.map(UltraOfferCopy.message))
    }

    /// One VoiceOver announcement per update, so one piece of news never cuts another off: what appeared or changed, the lines first, then
    /// the message. The first look (`onChange(initial:)` reports it with the old value equal to the new) says everything there is. Empty
    /// when nothing new is to be said.
    nonisolated static func announcement(from old: UltraOfferNews, to new: UltraOfferNews) -> [LocalizedStringResource] {
        let firstLook = old == new
        var spoken: [LocalizedStringResource] = []
        if firstLook || old.lines.map(\.key) != new.lines.map(\.key) { spoken += new.lines }
        if let message = new.message, firstLook || old.message?.key != message.key { spoken.append(message) }
        return spoken
    }

    /// How "Don't show again" is offered: hidden, shown but waiting, or ready.
    enum DoNotShowAgain: Equatable { case hidden, disabled, enabled }

    /// "Don't show again" hides the Settings row, so it is offered only where the row may go: not while a purchase is being confirmed (the
    /// row is how the listener comes back to it), and not for a plan. Where it is offered it waits, like Restore, while a purchase or a
    /// restore is in flight, so the row is not hidden while its answer is on the way.
    nonisolated static func doNotShowAgain(for state: UltraOfferState, isBuying: Bool, isRestoring: Bool) -> DoNotShowAgain {
        switch state {
        case .confirming, .plan, .nothing: .hidden
        case .buy, .webBilledPro: isBuying || isRestoring ? .disabled : .enabled
        }
    }

    var body: some View {
        let doNotShowAgain = Self.doNotShowAgain(for: state, isBuying: isBuying, isRestoring: isRestoring)
        VStack(spacing: 24) {
            // The header is drawn in the arms that show something, so a sheet closing for a plan or for nothing never shows a bare header.
            switch state {
            case .buy:
                header
                points
                purchase
                termsAndPrivacy
            case .confirming(let waitingForApproval):
                header
                points
                UltraOfferNotice(lines: news.lines)
                if Self.offersRestoreWhileConfirming(waitingForApproval: waitingForApproval, isOverdue: confirmingIsOverdue) {
                    restoreControls
                }
            case .webBilledPro(let link):
                header
                webBilledLines(link: link)
            case .plan, .nothing:
                EmptyView()
            }
            if doNotShowAgain != .hidden {
                // The Pro sheet's "Don't show this again" is drawn the same way, caption in the secondary colour.
                Button(action: onDoNotShowAgain) {
                    Text(UltraOfferCopy.doNotShowAgain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityHint(String(localized: UltraOfferCopy.hideRowHint))
                .disabled(doNotShowAgain == .disabled)
            }
        }
        .padding(.vertical, 32)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        // The one place the offer section posts an announcement (the sheet around it posts one more, "YourPods Ultra is on.", when the
        // server confirms the purchase): its news, when it first appears and whenever it changes, as one announcement per update.
        .onChange(of: news, initial: true) { old, new in
            let spoken = Self.announcement(from: old, to: new).map { String(localized: $0) }
            guard !spoken.isEmpty else { return }
            AccessibilityNotification.Announcement(spoken.joined(separator: " ")).post()
        }
    }

    /// What this offer says beyond its fixed text: drawn by the body and spoken by its one announcement.
    private var news: UltraOfferNews {
        Self.news(for: state, message: message, isOverdue: confirmingIsOverdue, isSandboxBuild: isSandboxBuild)
    }

    // MARK: - Parts

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(UltraOfferCopy.title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal)
    }

    /// What Ultra adds: one list, each point its own readable element.
    private var points: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(UltraOfferCopy.points.enumerated()), id: \.offset) { _, point in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(width: markWidth)
                        .accessibilityHidden(true)
                    Text(point)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
    }

    private var purchase: some View {
        let subscription = Self.subscribe(price: price, yearlyPrice: yearlyPrice, selectedPlan: selectedPlan)
        return VStack(spacing: 12) {
            // With the yearly plan offered, the choice of plan takes the single price line's place.
            if let price, let yearlyPrice {
                UltraPlanPicker(monthlyPrice: price, yearly: yearlyPrice, selected: subscription.plan, onSelect: onSelectPlan)
                    .disabled(!Self.pickerIsEnabled(isBuying: isBuying, isRestoring: isRestoring))
                    .padding(.horizontal, 24)
            } else if let price {
                Text(UltraOfferCopy.price(price))
                    .font(.title3.weight(.semibold))
            }
            Text(UltraOfferCopy.renewal(for: subscription.plan))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            UltraAIDisclosure()
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button {
                onBuy()
            } label: {
                HStack {
                    Text(UltraOfferCopy.buy).font(.headline)
                    if isBuying {
                        // The button is disabled while buying and says what it is; the spinner adds nothing to speak.
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!Self.subscribeIsEnabled(price: price, isBuying: isBuying, isRestoring: isRestoring))
            .accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price: subscription.price, plan: subscription.plan))
            .padding(.horizontal, 32)
            restoreControls
        }
    }

    /// Restore Purchases and the message under it (the news's, so the offer's one announcement speaks it): in the offer, and while an
    /// overdue confirmation waits. One control, so both follow `restoreIsEnabled`; which message each shows is `messageUnderRestore`'s.
    private var restoreControls: some View {
        VStack(spacing: 12) {
            Button {
                onRestore()
            } label: {
                HStack(spacing: 4) {
                    Text(UltraOfferCopy.restore)
                    if isRestoring { ProgressView().controlSize(.mini).accessibilityHidden(true) }
                }
                .font(.subheadline)
            }
            .disabled(!Self.restoreIsEnabled(isBuying: isBuying, isRestoring: isRestoring))
            if let message = news.message {
                UltraOfferNotice(text: message)
            }
        }
    }

    /// The same Terms and Privacy links, with the same labels, as the Pro sheet.
    private var termsAndPrivacy: some View {
        HStack(spacing: 4) {
            Link("Terms", destination: AppURLs.termsOfService)
            Text(verbatim: "·").foregroundStyle(.tertiary)
            Link("Privacy", destination: AppURLs.privacyPolicy)
        }
        .font(.caption2)
    }

    /// Pro billed on the web: the statement, and, where the state carries the account link, the step and the link to take it. The link is
    /// the state's own; this view never builds one.
    private func webBilledLines(link: URL?) -> some View {
        VStack(spacing: 12) {
            Text(UltraOfferCopy.webBilled)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let link {
                Text(UltraOfferCopy.webBilledAdd)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                Link(destination: link) { Text(UltraOfferCopy.webBilledLink) }
            }
        }
        .padding(.horizontal)
    }
}

/// What the offer says beyond its fixed text: the confirming arm's lines and the message under Restore. One value, so what is drawn and
/// what VoiceOver hears never differ. Compared by key: none of these words takes an argument.
struct UltraOfferNews: Equatable {
    var lines: [LocalizedStringResource] = []
    var message: LocalizedStringResource?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lines.map(\.key) == rhs.lines.map(\.key) && lhs.message?.key == rhs.message?.key
    }
}

/// Lines of news, drawn centred: the purchase is being confirmed (or that is overdue, and what to do), or what a purchase or a restore came
/// to. It says nothing itself: `UltraOfferContent` speaks every line and the message as one announcement per update
/// (`UltraOfferContent.announcement(from:to:)`), so one piece of news never cuts another off.
struct UltraOfferNotice: View {
    let lines: [LocalizedStringResource]

    init(text: LocalizedStringResource) {
        lines = [text]
    }

    init(lines: [LocalizedStringResource]) {
        self.lines = lines
    }

    var body: some View {
        VStack(spacing: 8) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
            }
        }
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .padding(.horizontal)
    }
}
