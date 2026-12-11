import SwiftUI

/// When the Settings Ultra row shows. Pure, so it is tested without SwiftUI; the row asks `keepsRow` and nothing else.
enum UltraOfferRowPolicy {
    /// Whether the row shows for `state`: for the offer (`.buy`) only to an account that already has Pro (`accountHasPro`), because a
    /// listener without Pro is offered Ultra on the plan screen from the YourPods Pro row, and for the web-billed
    /// Pro line, in both cases unless the listener chose "Don't show again" (`dismissed`). Always while a purchase is being confirmed, so
    /// the sheet it hosts is never torn down mid-purchase and the listener can come back to the wait. Never for a plan (Settings' Ultra
    /// section shows it) or for nothing.
    static func showsRow(state: UltraOfferState, dismissed: Bool, accountHasPro: Bool) -> Bool {
        switch state {
        case .buy: accountHasPro && !dismissed
        case .webBilledPro: !dismissed
        case .confirming: true
        case .plan, .nothing: false
        }
    }

    /// Whether the row stays in the view hierarchy: whenever it shows, and for as long as its sheet is up whatever the state has become.
    /// A confirmed purchase turns the state into a plan, the offer can go, and "Don't show again" sets the dismissal, all while the sheet
    /// is still on screen; removing the row then would tear down the sheet it hosts (the hazard `ProNudgeRow.showsRow` documents).
    static func keepsRow(state: UltraOfferState, dismissed: Bool, accountHasPro: Bool, sheetPresented: Bool) -> Bool {
        showsRow(state: state, dismissed: dismissed, accountHasPro: accountHasPro) || sheetPresented
    }
}

/// The Ultra row in Settings, beside the Pro row (the first Ultra surface an account WITHOUT Ultra may see). It
/// opens the Ultra offer sheet. Whether it draws is the offer model's policy (`UltraOfferRowPolicy`), so until the server's answer arrives,
/// or when the account has no eligible offer, the row stays hidden.
///
/// The model is read as an optional, because a macOS sheet inherits no environment (the Mac's hidden-Settings sheet), and a required
/// read of a missing object traps there. With no model the row draws nothing. The subscription manager is read the same way: without
/// it the account counts as having no Pro, so the offer is not shown.
struct UltraOfferRow: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?
    @Environment(SubscriptionManager.self) private var subscriptionManager: SubscriptionManager?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showSheet = false

    /// At accessibility sizes the icon sits above the text instead of beside it, as in `ProNudgeRow`.
    private var stacksVertically: Bool { dynamicTypeSize.isAccessibilitySize }

    private var layout: AnyLayout {
        stacksVertically ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                         : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
    }

    var body: some View {
        if let ultraOfferModel,
           UltraOfferRowPolicy.keepsRow(state: ultraOfferModel.state, dismissed: settings.ultraOfferDismissed,
                                       accountHasPro: subscriptionManager?.isPro ?? false, sheetPresented: showSheet) {
            Section {
                // The sheet hangs on the Button, not on the Section: presentation modifiers on a Section inside a Form are unreliable.
                Button {
                    showSheet = true
                } label: {
                    layout {
                        Image(systemName: "sparkles")
                            .font(.title2)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(UltraOfferCopy.rowTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(UltraOfferCopy.rowSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !stacksVertically {
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    // VoiceOver reads the title and the line as the button's one label.
                    .accessibilityElement(children: .combine)
                }
                // `.plain` stops the list-row Button from tinting the whole label with the accent colour.
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .sheet(isPresented: $showSheet) {
                    UltraOfferSheet(onDoNotShowAgain: {
                        settings.ultraOfferDismissed = true
                        showSheet = false
                    })
                    // A Mac sheet inherits no environment: without the model the sheet would close at once.
                    .environment(ultraOfferModel)
                }
            }
        }
    }
}
