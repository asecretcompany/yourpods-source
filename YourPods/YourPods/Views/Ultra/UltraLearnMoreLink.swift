import SwiftUI

/// The line every Ultra purchase card shows just above its buy button: Ultra is an AI feature, and buying and using it sends the
/// chosen episodes, linked to the account, to AI on YourPods' servers (App Store guideline 5.1.2(i)). Plain text
/// inside the card, so VoiceOver reads it before the button. The details are on the website, behind `UltraLearnMoreLink`.
struct UltraAIDisclosure: View {
    var body: some View {
        Text(PlanChoiceCopy.aiDisclosure)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Learn more about Ultra": a link to the Ultra page, shown only where `UltraLearnMorePolicy` allows it. It ships
/// switched off, and shows on the US storefront alone, so while the policy is off it draws nothing and asks StoreKit nothing.
struct UltraLearnMoreLink: View {
    /// What the storefront read has answered. `unread` is not "no storefront": that is `read(nil)`.
    private enum Storefront: Equatable {
        case unread
        case read(String?)
    }

    @Environment(EntitlementStore.self) private var entitlements: EntitlementStore?
    @State private var storefront = Storefront.unread
    private let isEnabled: Bool

    /// - Parameter isEnabled: `UltraLearnMorePolicy.isEnabled`; tests pass their own.
    init(isEnabled: Bool = UltraLearnMorePolicy.isEnabled) {
        self.isEnabled = isEnabled
    }

    var body: some View {
        Group {
            switch storefront {
            case .unread:
                // A `.task` on empty content never runs, so until the storefront is read an enabled link holds a zero-size
                // placeholder for it to attach to. A disabled one has nothing to read and stays empty.
                if isEnabled { Color.clear.frame(width: 0, height: 0) }
            case .read(let code):
                if UltraLearnMorePolicy.showsLink(isEnabled: isEnabled, storefrontCountryCode: code),
                   let url = UltraLearnMorePolicy.url {
                    Link(destination: url) { Text(PlanChoiceCopy.learnMore) }
                        .font(.subheadline)
                }
            }
        }
        .task {
            // A modifier on a `Group` follows its children: the `Link` that replaces the placeholder runs this again.
            guard isEnabled, storefront == .unread else { return }
            storefront = .read(await entitlements?.appStore.storefrontCountryCode())
        }
    }
}
