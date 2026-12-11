import SwiftUI
import os

/// The first section of the Ultra pane of Settings (in the web's order): the allowance meter once the store has read it, then
/// a button that opens the Ultra page, then the plan line and Manage (`UltraPlanLine`: how Ultra is billed and where to manage it, drawn
/// only once the server has reported the plan).
///
/// The section is not the gate: `SettingsView` builds it inside `if ultraStore?.isEnabled == true`, its one call site
/// (`UltraDarkGuardTests`). It reads the store only for the allowance it draws. On the Mac the Settings window is its own scene, and
/// `go(to:)` only changes state the main window may not be showing (or may have closed), so the button also raises the existing main
/// window through the menu bar lifecycle, which opens one only if none exists (`openWindow(id:)` on a `WindowGroup` would create a second). The
/// hidden-Settings sheet in the main window has no lifecycle: there the sheet itself closes (`goClosingModal`).
///
/// VoiceOver: the heading carries the header trait, the meter reads as one element ("97% left, Renews on Nov 1, 2026"), and the button
/// is named by its title, then "New" while the store says a ready result is unopened ("Open Ultra, New").
struct UltraAllowanceSettingsSection: View {
    @Environment(\.ultraStore) private var ultraStore
    @Environment(NavigationState.self) private var navigationState
    #if os(macOS)
    // Optional: the hidden-Settings sheet in the main window injects no lifecycle (a macOS sheet inherits nothing), and a required
    // `@Environment` read traps there. Nil is that sheet.
    @Environment(MacMenuBarLifecycle.self) private var lifecycle: MacMenuBarLifecycle?
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")
    #endif

    var body: some View {
        Section {
            if let credits = ultraStore?.credits {
                UltraCreditMeter(credits: credits)
            }
            Button {
                #if os(macOS)
                if let lifecycle {
                    navigationState.go(to: .ultra)
                    lifecycle.raiseMainWindow()
                } else {
                    Self.logger.debug("⟦ULTRA⟧ Open Ultra: no menu bar lifecycle in this scene (the hidden-Settings sheet); closing the sheet instead of raising a window")
                    navigationState.goClosingModal(to: .ultra)
                }
                #else
                navigationState.goClosingModal(to: .ultra)
                #endif
            } label: {
                // "New" is a word beside the title, not a dot. The label is one element, so VoiceOver reads "Open Ultra, New".
                HStack(spacing: 8) {
                    Text(UltraPageCopy.openUltra)
                    if ultraStore?.hasNew == true {
                        Text(UltraPageCopy.newMark)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                            .fixedSize()
                    }
                }
                .accessibilityElement(children: .combine)
            }
            UltraPlanLine()
        } header: {
            Label(UltraPageCopy.allowanceHeading, systemImage: "sparkles")
                .accessibilityAddTraits(.isHeader)
        }
    }
}
