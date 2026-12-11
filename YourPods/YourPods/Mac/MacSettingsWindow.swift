// YourPods/YourPods/Mac/MacSettingsWindow.swift
import SwiftUI

/// The Settings window (⌘,): one tab per available Mac Settings pane. Shared panes use
/// `SettingsView`; transcription uses the app-owned local composition.
struct MacSettingsWindow: View {
    @Environment(MacUnlockPresenter.self) private var macUnlockPresenter
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    // The optional key, never `@Environment(UltraStore.self)`: its flag decides whether the YourPods Ultra tab exists.
    @Environment(\.ultraStore) private var ultraStore
    @State private var selection: SettingsPane = .general

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button {
                    macUnlockPresenter.requestMacUnlock(from: .settingsWindow)
                } label: {
                    Label(String(localized: "macUnlock.title", defaultValue: "Mac Extras"), systemImage: "macwindow")
                }
                .accessibilityHint(String(localized: "macUnlock.settingsHint", defaultValue: "View or restore your Mac Extras purchase."))
                .padding()
            }
            TabView(selection: $selection) {
                ForEach(SettingsPane.visibleMacTabs(transcriptProviderAvailable: transcriptPresentation?.episodeResolver != nil, ultraEnabled: ultraStore?.isEnabled == true)) { pane in
                    Group {
                        if pane == .localAgentAccess {
                            MacAgentAccessSettings()
                        } else if pane == .menuBar {
                            Form {
                                MenuBarSettingsView(requestMacUnlock: macUnlockPresenter.requestCallback(for: .settingsWindow))
                            }
                            .formStyle(.grouped)
                        } else if pane == .transcription {
                            if let composition = transcriptPresentation as? MacTranscriptUIComposition {
                                TranscriptionSettingsView(composition: composition)
                            } else {
                                ProgressView(String(localized: "transcription.preparing", defaultValue: "Preparing transcription…"))
                            }
                        } else {
                            SettingsView(pane: pane)
                        }
                    }
                    .tabItem { Label(pane.title, systemImage: pane.systemImage) }
                    .tag(pane)
                }
            }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 480, idealHeight: 640)
        // A tab that is gone cannot stay selected: an account that loses Ultra while the window shows its tab lands on General.
        .onChange(of: ultraStore?.isEnabled) { _, enabled in
            if enabled != true, selection == .ultra { selection = .general }
        }
    }
}
