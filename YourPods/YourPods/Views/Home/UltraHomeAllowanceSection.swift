import SwiftUI

/// Home's Ultra allowance section, the web's `UltraHomeAllowance`: a heading and one
/// button that opens the Ultra page. The button holds the allowance meter ("62% left", the renewal date and the bar) or, when the
/// listener has switched the allowance gauge on, the same two lines beside the gauge's dial, larger than the ring in the chrome.
///
/// It is drawn for an account with Ultra whose credits carry an allowance, and for no other: with no usable allowance nothing is
/// drawn, the heading included. `HomeSectionResolver` and the Home editor keep it from every other account, and this view checks
/// the flag again because it is the one that draws.
///
/// It reads its own state, as every Home section does (`HomeView` reads almost nothing, so one section's change never re-evaluates
/// the rest). It opens Ultra through `goClosingModal(to:)`, never `go(to:)`: a hidden Home is drawn in the hidden-destination sheet,
/// where `go(to:)` would switch tabs behind it.
///
/// VoiceOver reads the heading as a header, then the button as its two lines ("97% left, Renews on Nov 1, 2026"), hinting "Opens
/// Ultra." The button has no label override, because one would replace the spoken percentage; the dial and the bar are hidden.
struct UltraHomeAllowanceSection: View {
    @Environment(\.ultraStore) private var ultraStore
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState

    var body: some View {
        if ultraStore?.isEnabled == true, let credits = ultraStore?.credits, let share = UltraGauge.share(credits) {
            VStack(alignment: .leading, spacing: 12) {
                Text(UltraPageCopy.allowanceHeading)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal)

                Button {
                    navigationState.goClosingModal(to: .ultra)
                } label: {
                    Group {
                        if settings.ultraGauge {
                            HStack(spacing: 12) {
                                UltraGaugeDial(share: share, size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(UltraCreditMeter.lines(credits).enumerated()), id: \.offset) { index, line in
                                        Text(line)
                                            .font(index == 0 ? .headline : .subheadline)
                                            .foregroundStyle(index == 0 ? .primary : .secondary)
                                    }
                                }
                            }
                        } else {
                            UltraCreditMeter(credits: credits)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                .accessibilityElement(children: .combine)
                .accessibilityHint(UltraGaugeCopy.openHint)
            }
        }
    }
}
