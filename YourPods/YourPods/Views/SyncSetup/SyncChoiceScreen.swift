import SwiftUI

/// Screen 2: keep it on this device (Vault Mode) or sync to other devices. Screen 2b:
/// which sync, YourPods or my own server. An entry with no local choice opens on 2b. The one-time Sync Unlock is stated
/// in the footer of both.
struct SyncChoiceScreen: View {
    let flow: SyncSetupFlow

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if flow.step == .chooseSync {
                    SyncSetupHeader(title: SyncChoiceCopy.chooseSyncTitle, subtitle: SyncChoiceCopy.chooseSyncSubtitle)
                    SyncChoiceButton(title: SyncChoiceCopy.yourPodsTitle, line: SyncChoiceCopy.yourPodsLine,
                                     tag: flow.yourPodsAlreadyAdded ? SyncChoiceCopy.alreadyAdded : SyncChoiceCopy.syncUnlockTag,
                                     symbol: "cloud",
                                     isEnabled: !flow.yourPodsAlreadyAdded && !flow.isWorking) { flow.chooseYourPods() }
                    SyncChoiceButton(title: SyncChoiceCopy.ownServerTitle, line: SyncChoiceCopy.ownServerLine,
                                     tag: SyncChoiceCopy.syncUnlockTag, symbol: "server.rack",
                                     isEnabled: !flow.isWorking) { flow.chooseOwnServer() }
                } else {
                    SyncSetupHeader(title: SyncChoiceCopy.chooseTitle, subtitle: SyncChoiceCopy.chooseSubtitle)
                    SyncChoiceButton(title: SyncChoiceCopy.localTitle, line: SyncChoiceCopy.localLine,
                                     tag: SyncChoiceCopy.localTag, symbol: Self.localSymbol,
                                     isEnabled: !flow.isWorking) { flow.chooseLocal() }
                    SyncChoiceButton(title: SyncChoiceCopy.syncTitle, line: SyncChoiceCopy.syncLine,
                                     tag: SyncChoiceCopy.syncUnlockTag, symbol: "arrow.triangle.2.circlepath",
                                     isEnabled: !flow.isWorking) { flow.chooseSync() }
                }
                if let error = flow.errorMessage { SyncSetupErrorLine(message: error) }
                SyncUnlockFooter()
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
    }

    private static var localSymbol: String {
        #if os(macOS)
        "lock.laptopcomputer"
        #else
        "lock.iphone"
        #endif
    }
}

/// One choice: a single button whose label holds its title, line and tag, so VoiceOver reads them as one.
///
/// At accessibility sizes the icon sits above the text instead of beside it: in a row the text column was a sliver and
/// words broke mid-word ("gpodder.net"). The layout is the only thing that changes; it is still one element.
struct SyncChoiceButton: View {
    let title: LocalizedStringResource
    let line: LocalizedStringResource
    let tag: LocalizedStringResource?
    let symbol: String
    var isEnabled = true
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The icon is `.title2`, so its column grows with it. A literal width let a large icon overflow into the title.
    @ScaledMetric(relativeTo: .title2) private var iconWidth: CGFloat = 32

    private var stacksVertically: Bool { dynamicTypeSize.isAccessibilitySize }

    private var layout: AnyLayout {
        stacksVertically ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                         : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
    }

    var body: some View {
        Button(action: action) {
            layout {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: iconWidth, alignment: stacksVertically ? .leading : .center)
                    .accessibilityHidden(true)
                // Every line wraps: a translated tag runs to 45 characters, and Dynamic Type grows all three.
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let tag {
                        Text(tag)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                // The chevron has no room to be useful in the stacked layout, and the whole card is the button.
                if !stacksVertically {
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.gray.opacity(0.1)))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}
