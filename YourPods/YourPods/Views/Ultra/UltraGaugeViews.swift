import SwiftUI

/// The picture of the allowance as a share: a thin track circle and an arc over it, from the top,
/// as long as the share and in the level's colour (`UltraGaugeLevel.tint`, the colour the meter's bar uses). It is only a picture: a
/// caller that draws it speaks the percentage in words, so VoiceOver skips the dial (colour is never the only signal). It reads no
/// environment, is not animated (Reduce Motion), and draws whatever share it is given: the gate belongs to the caller
/// (`UltraGaugeRing`, and Home's allowance section, which draws it larger).
struct UltraGaugeDial: View {
    let share: Double
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: 3)
            Circle()
                .trim(from: 0, to: share)
                .stroke(UltraGauge.level(share).tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The optional allowance ring in the app's own chrome (the sync contract "persistently in its own chrome"): a small
/// dial of how much of this month's allowance is left. The mini player holds it on an iPhone and the sidebar's bottom bar holds it on an
/// iPad in regular width and on the Mac. The ring never replaces the Ultra tab's icon.
///
/// The ring is its own gate, so a caller only places it. It draws when this presentation's placement is its own
/// (`UltraGaugePlacement.current(for:)`: compact tabs are the mini player, the sidebar is the sidebar) and `UltraGauge.ringShare` returns
/// a share: the account has Ultra, the synced switch `ultraGauge` is on and the credits carry an allowance. Otherwise it draws nothing.
/// `NowPlayingBar.body` re-evaluates at 2 Hz, so the bar only instantiates the ring and reads none of this itself.
///
/// The first press shows a small popover, "Monthly · N% left" over the renewal date; a press on the popover opens the Ultra page. A press
/// on the ring while the popover shows would go through `UltraGaugePress` to the Ultra page too, but a native popover takes any press
/// outside it and only closes (the Mac may differ). Opening goes through `goClosingModal(to:)`, never `go(to:)`: the hidden-destination
/// sheet draws the mini player too, and from there `go(to:)` would switch tabs behind it. The press lands on the dial's whole 22 pt
/// square, not only its 3 pt stroke.
///
/// VoiceOver: the dial is hidden, and the ring is one button named "Ultra allowance: N% of this month's left" with the renewal date as its
/// value. One activation opens the Ultra page without the popover: the label and value already say what the popover says. The Mac
/// tooltip repeats the label.
struct UltraGaugeRing: View {
    let placement: UltraGaugePlacement

    @Environment(\.ultraStore) private var ultraStore
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.navigationPresentation) private var navigationPresentation
    @State private var showsPopover = false

    var body: some View {
        if UltraGaugePlacement.current(for: navigationPresentation) == placement,
           let share = UltraGauge.ringShare(isUltra: ultraStore?.isEnabled == true, gaugeOn: settings.ultraGauge, credits: ultraStore?.credits) {
            let percent = UltraGauge.percent(share)
            Button {
                press()
            } label: {
                // A stroked circle is hit-tested on its stroke only: without the shape, a press on the ring's centre does nothing.
                UltraGaugeDial(share: share, size: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(UltraGaugeCopy.accessibilityLabel(percent))
            .accessibilityValue(UltraGaugeCopy.renewalValue(ultraStore?.credits?.refillAt))
            .accessibilityHint(UltraGaugeCopy.openHint)
            .accessibilityAction { openUltra() }
            .macTooltip(UltraGaugeCopy.accessibilityLabel(percent))
            .popover(isPresented: $showsPopover) {
                UltraGaugePopover(
                    month: UltraGaugeCopy.month(percent),
                    renews: ultraStore?.credits?.refillAt.map { UltraPageCopy.refill($0) },
                    onOpen: openUltra
                )
                .presentationCompactAdaptation(.popover)
            }
        }
    }

    /// The press on the ring: the first shows the popover, one while it shows opens the Ultra page.
    private func press() {
        switch UltraGaugePress.next(popoverShown: showsPopover) {
        case .showPopover: showsPopover = true
        case .openUltra: openUltra()
        }
    }

    /// Close the popover, then open the Ultra page. Inside the hidden-destination sheet this also closes the sheet when Ultra is a visible
    /// tab; anywhere else it is `go(to:)`.
    private func openUltra() {
        showsPopover = false
        navigationState.goClosingModal(to: .ultra)
    }
}

/// The ring's small popover: "Monthly · N% left" over "Renews on <date>" (no second line without a date), as one
/// button that opens the Ultra page. The popover's own button is the second activation on every platform.
///
/// It reads no environment: on the Mac a popover is its own window and inherits no managers (`MacSheetEnvironmentSweepTests`), so the
/// ring hands it the two lines and the action. VoiceOver reads the two lines as one element and hints "Opens Ultra."
struct UltraGaugePopover: View {
    let month: String
    let renews: String?
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 2) {
                Text(month)
                    .font(.headline)
                if let renews {
                    Text(renews)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            // The padding and the room beside a shorter second line are part of the press, as the whole popover is the button.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(UltraGaugeCopy.openHint)
    }
}
