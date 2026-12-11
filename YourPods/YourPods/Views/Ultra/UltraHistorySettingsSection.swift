import SwiftUI

/// Delete Ultra history, as the web's Settings › Ultra draws it: a button that opens the
/// question in place, under it. While the call is out both answers are disabled and "One moment…" shows. A failure keeps the question
/// open with its line, so the listener can try again; nothing was removed. Success closes the question and says so.
///
/// Placed by `SettingsView`: at the bottom of the Ultra pane while the account has Ultra, and in Sync & Account for a lapsed account
/// whose `GET /account/ultra` says `ultraHistory`. Draws nothing without a purger.
struct UltraHistorySettingsSection: View {
    let purger: UltraHistoryPurger?

    private enum Line { case done, failed }
    @State private var asking = false
    @State private var line: Line?

    var body: some View {
        if let purger {
            Section {
                Button(UltraHistoryCopy.button, role: .destructive) {
                    line = nil
                    asking = true
                }
                .disabled(asking)
                if asking {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(UltraHistoryCopy.confirmTitle)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text(UltraHistoryCopy.confirmBody)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    Button(UltraHistoryCopy.confirmButton, role: .destructive) {
                        Task { await send(purger) }
                    }
                    .disabled(purger.isPurging)
                    Button(UltraHistoryCopy.cancelButton) {
                        asking = false
                        line = nil
                    }
                    .disabled(purger.isPurging)
                    if purger.isPurging {
                        Text(UltraHistoryCopy.inFlight)
                            .foregroundStyle(.secondary)
                    }
                }
                if let line {
                    Text(line == .done ? UltraHistoryCopy.done : UltraHistoryCopy.failed)
                        .font(.callout)
                        .foregroundStyle(line == .done ? Color.secondary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func send(_ purger: UltraHistoryPurger) async {
        line = nil
        switch await purger.purge() {
        case .deleted:
            asking = false
            line = .done
            AccessibilityNotification.Announcement(UltraHistoryCopy.done).post()
        case .failed:
            line = .failed
            AccessibilityNotification.Announcement(UltraHistoryCopy.failed).post()
        case .noAccount, .accountChanged:
            asking = false
        case .busy:
            break
        }
    }
}

/// The purge control's words: the web's (`ultra.history.*`), translated.
enum UltraHistoryCopy {
    static var button: String {
        String(localized: "ultra.history.button", defaultValue: "Delete Ultra history",
               comment: "Settings button: deletes everything the server holds that ties the account to Ultra, on all devices. 'Ultra' is a product name and is not translated.")
    }
    static var confirmTitle: String {
        String(localized: "ultra.history.confirmTitle", defaultValue: "Delete your Ultra history?",
               comment: "Question shown under the Delete Ultra history button before anything is deleted. 'Ultra' is a product name and is not translated.")
    }
    static var confirmBody: String {
        String(localized: "ultra.history.confirmBody",
               defaultValue: "This removes the episodes you've unlocked, your automatic podcasts, your ratings, the moments and topics in your Up Next and your lists, and your translations of Ultra text, on all your devices. Your allowance isn't refunded, and unlocking an episode again uses allowance again.",
               comment: "Explains the Delete Ultra history question. 'Allowance' is the monthly number of episodes Ultra may unlock (never 'credits'). 'Up Next' is the app's queue. 'Ultra' is a product name and is not translated.")
    }
    static var confirmButton: String {
        String(localized: "ultra.history.confirm", defaultValue: "Delete history",
               comment: "Destructive button that answers 'Delete your Ultra history?' and deletes it.")
    }
    static var cancelButton: String {
        String(localized: "ultra.history.cancel", defaultValue: "Not now",
               comment: "Button that answers 'Delete your Ultra history?' and deletes nothing.")
    }
    static var inFlight: String {
        String(localized: "ultra.history.inFlight", defaultValue: "One moment…",
               comment: "Shown while the Ultra history is being deleted.")
    }
    static var done: String {
        String(localized: "ultra.history.done", defaultValue: "Your Ultra history is deleted.",
               comment: "Shown after the Ultra history was deleted. 'Ultra' is a product name and is not translated.")
    }
    static var failed: String {
        String(localized: "ultra.history.failed", defaultValue: "Your Ultra history couldn't be deleted. Try again.",
               comment: "Shown when deleting the Ultra history failed; nothing was deleted and the listener may try again. 'Ultra' is a product name and is not translated.")
    }
}
