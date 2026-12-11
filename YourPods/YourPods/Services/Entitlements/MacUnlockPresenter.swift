import SwiftUI
import os

/// One presentation owner for the existing main/Settings scenes and future Mac utilities.
enum MacUnlockPresentationContext: CaseIterable {
    case mainWindow, settingsWindow, transcriptSearchWindow, liveCaptionsWindow, transcriptSheet
}

@MainActor @Observable
final class MacUnlockPresenter {
    private static let logger = Logger(subsystem: "com.yourpods", category: "mac-unlock")
    private(set) var activeContext: MacUnlockPresentationContext?

    /// Keeps the first requesting window active until its sheet closes.
    func requestMacUnlock(from context: MacUnlockPresentationContext) {
        guard activeContext == nil else {
            Self.logger.debug("⟦mac-unlock⟧ presentation already active")
            return
        }
        activeContext = context
    }

    /// A contextual action that feature consumers can pass to a locked affordance.
    func requestCallback(for context: MacUnlockPresentationContext) -> @MainActor () -> Void {
        { [weak self] in self?.requestMacUnlock(from: context) }
    }

    /// Clears one presentation; repeated dismissals publish no further changes.
    func dismiss() {
        guard activeContext != nil else { return }
        activeContext = nil
    }

    /// Only this context can present or dismiss its sheet; inactive windows cannot dismiss another.
    func binding(for context: MacUnlockPresentationContext) -> Binding<Bool> {
        Binding(get: { self.activeContext == context }, set: { presented in
            if presented { self.requestMacUnlock(from: context) }
            else if self.activeContext == context { self.dismiss() }
        })
    }
}
