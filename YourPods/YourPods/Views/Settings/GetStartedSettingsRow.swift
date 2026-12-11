import SwiftUI
import os

/// "Show Getting Started" (Settings → About): puts the "Get started" card back on Home and goes there.
enum GetStartedReopen {
    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    /// Sets the record active (clearing the device marks: hand ticks, saw-example, saw-everywhere; never the played latch or a
    /// real fact) and goes Home. A tab switch, or Home presented modally when its tab is hidden. Settings can itself be the
    /// hidden-destination sheet, so the move is `goClosingModal(to:)`: a visible Home is selected and that sheet closes, instead
    /// of the tab changing behind it; Home already shown in that sheet is left open. With no `NavigationState` (a scene that
    /// doesn't inject one) the card still comes back.
    @MainActor static func perform(settings: SettingsManager, navigation: NavigationState?) {
        settings.getStarted = settings.getStarted.reopened()
        logger.notice("⟦GETSTARTED⟧ reopened from Settings")
        guard let navigation else {
            logger.debug("⟦GETSTARTED⟧ reopen: no navigation state in this scene; the card is back but Home is not opened")
            return
        }
        // `goClosingModal` closes the sheet when it ends up showing what it showed before, so Home already presented in it (the
        // Mac's Settings window clicking while the main window shows Home modally) would be closed, not left open.
        guard navigation.modalDestination != .home else {
            logger.debug("⟦GETSTARTED⟧ reopen: Home is already presented modally; leaving it open")
            return
        }
        navigation.goClosingModal(to: .home)
    }
}

/// The About row that brings the "Get started" card back.
///
/// Its own view so that `SettingsView` never reads `NavigationState` on the Mac: the Mac's Settings window is its own scene and the
/// hidden-Settings sheet in the main window injects no menu bar lifecycle (a macOS sheet inherits nothing), so a required read of
/// either traps there. Both are optional. With a lifecycle, the main window is raised after the move (`go` only changes state the
/// main window may not be showing, or may have closed); without one, the sheet itself closed.
///
/// VoiceOver: the button is named by its title and carries a hint that says what it does.
struct GetStartedSettingsRow: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState: NavigationState?
    #if os(macOS)
    @Environment(MacMenuBarLifecycle.self) private var lifecycle: MacMenuBarLifecycle?
    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")
    #endif

    var body: some View {
        Button {
            GetStartedReopen.perform(settings: settings, navigation: navigationState)
            #if os(macOS)
            if let lifecycle {
                lifecycle.raiseMainWindow()
            } else {
                Self.logger.debug("⟦GETSTARTED⟧ Show Getting Started: no menu bar lifecycle in this scene (the hidden-Settings sheet); no window to raise")
            }
            #endif
        } label: {
            Label(GetStartedCopy.showGettingStarted, systemImage: "checklist")
        }
        .accessibilityHint(GetStartedCopy.showGettingStartedHint)
    }
}
