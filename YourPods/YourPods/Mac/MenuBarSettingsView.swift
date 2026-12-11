#if os(macOS)
import AppKit
import SwiftUI
import YourPodsMenuBarKit

/// Injected app actions; platform state and preferences remain with their owners.
@MainActor struct MenuBarSettingsActions {
    let unlocked: () -> Bool
    let visible: () -> Bool
    let login: () -> Bool
    let heldShortcut: () -> String?
    let requestMacUnlock: () -> Void
    let changeVisibility: (Bool) -> Void
    let changeHotKey: (HotKeyChord) -> Bool
    let changeLogin: (Bool) -> Bool
    var isVisible: Bool { visible() }
    var launchAtLogin: Bool { login() }
    var shortcut: String? { heldShortcut() }
    func unlock() { requestMacUnlock() }
    func setVisible(_ value: Bool) { if unlocked() { changeVisibility(value) } }
    func setLaunchAtLogin(_ value: Bool) -> Bool { unlocked() && changeLogin(value) }
    func record(_ chord: HotKeyChord) -> String? {
        guard unlocked() else { return String(localized: "menuBar.locked", defaultValue: "Unlock the menu bar player to control your listening from the menu bar.") }
        if let rejection = chord.rejection { return rejection }
        return changeHotKey(chord) ? nil : String(localized: "menuBar.shortcutUnavailable", defaultValue: "This shortcut is unavailable. Your previous shortcut is unchanged.")
    }
}

/// Main-window presentation evidence is injected, never inferred from an entitlement.
@MainActor struct MacMenuBarDiscovery {
    let seen: () -> Bool
    let markSeen: () -> Void
    let tipsEnabled: () -> Bool
    func shouldPresent(statusVisible: Bool, mainWindowVisible: Bool) -> Bool { !seen() && tipsEnabled() && statusVisible && mainWindowVisible }
    @discardableResult func didAppear(statusVisible: Bool, mainWindowVisible: Bool) -> Bool {
        guard shouldPresent(statusVisible: statusVisible, mainWindowVisible: mainWindowVisible) else { return false }
        markSeen()
        return true
    }
    static func message(heldShortcut: String?) -> String {
        if let heldShortcut, !heldShortcut.isEmpty {
            return String(format: String(localized: "menuBar.discovery.shortcut", defaultValue: "YourPods is in your menu bar — press %@. If you can’t see it, your menu bar may be full."), locale: Locale.current, heldShortcut)
        }
        return String(localized: "menuBar.discovery.noShortcut", defaultValue: "YourPods is in your menu bar. If you can’t see it, your menu bar may be full.")
    }
}

nonisolated enum MenuBarAppearancePreferences {
    static func encode(_ settings: AppSettings) -> String {
        let s = settings.clamped
        let values: [String: Any] = [
            "titleMode": s.titleMode.rawValue, "titleScrollExtent": s.titleScrollExtent.rawValue,
            "titleScrollSpeed": s.titleScrollSpeed, "titleFontSize": s.titleFontSize, "maxWidth": s.maxWidth,
            "timeDisplay": s.timeDisplay.rawValue, "timePosition": s.timePosition.rawValue,
            "showChomper": s.showChomper, "showVisualizer": s.showVisualizer,
            "visualizerPosition": s.visualizerPosition.rawValue, "visualizerMotion": s.visualizerMotion.rawValue,
            "visualizerBars": s.visualizerBars, "visualizerBarThickness": s.visualizerBarThickness]
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: .sortedKeys),
              let encoded = String(data: data, encoding: .utf8) else { return "{}" }
        return encoded
    }
    static func decode(_ string: String?) -> AppSettings {
        guard let data = string?.data(using: .utf8),
              let values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return AppSettings() }
        var s = AppSettings()
        s.titleMode = TitleMode(rawValue: values["titleMode"] as? String ?? "") ?? s.titleMode
        s.titleScrollExtent = TitleScrollExtent(rawValue: values["titleScrollExtent"] as? String ?? "") ?? s.titleScrollExtent
        s.titleScrollSpeed = values["titleScrollSpeed"] as? Double ?? s.titleScrollSpeed
        s.titleFontSize = values["titleFontSize"] as? Double ?? s.titleFontSize
        s.maxWidth = values["maxWidth"] as? Double ?? s.maxWidth
        s.timeDisplay = TimeDisplay(rawValue: values["timeDisplay"] as? String ?? "") ?? s.timeDisplay
        s.timePosition = BarEdge(rawValue: values["timePosition"] as? String ?? "") ?? s.timePosition
        s.showChomper = values["showChomper"] as? Bool ?? s.showChomper
        s.showVisualizer = values["showVisualizer"] as? Bool ?? s.showVisualizer
        s.visualizerPosition = BarEdge(rawValue: values["visualizerPosition"] as? String ?? "") ?? s.visualizerPosition
        s.visualizerMotion = VisualizerMotion(rawValue: values["visualizerMotion"] as? String ?? "") ?? s.visualizerMotion
        s.visualizerBars = values["visualizerBars"] as? Int ?? s.visualizerBars
        s.visualizerBarThickness = values["visualizerBarThickness"] as? Double ?? s.visualizerBarThickness
        return s.clamped
    }
}

nonisolated enum MacMenuBarPreview {
    static func state(hasCurrent: Bool, playing: Bool, buffering: Bool, playbackError: Bool,
                      syncAttention: Bool, title: String, position: Double, duration: Double,
                      settings: AppSettings) -> BarState {
        BarState(status: MacMenuBarSnapshot.status(hasCurrent: hasCurrent, playing: playing,
            buffering: buffering, playbackError: playbackError, syncAttention: syncAttention),
            title: title, positionSec: position, durationSec: duration, settings: settings)
    }
}
/// Settings reads app-owned state; the locked preview never starts platform services.
struct MenuBarSettingsView: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(PlayerManager.self) private var player
    @Environment(PodcastManager.self) private var podcast
    @Environment(MacFeatureGate.self) private var gate
    @Environment(MacMenuBarLifecycle.self) private var lifecycle
    let requestMacUnlock: @MainActor () -> Void
    @State private var error: String?
    /// The system's launch-at-login state, re-read when the pane appears and when the app becomes active again
    /// (the user may have approved or removed the item in System Settings). Never the saved preference.
    @State private var loginStatus: LoginItemStatus = .notRegistered

    private var actions: MenuBarSettingsActions {
        MenuBarSettingsActions(unlocked: { gate.isMacUnlocked },
            visible: { lifecycle.controller?.isVisible == true },
            login: { loginStatus == .enabled },
            heldShortcut: { lifecycle.controller?.model.hotKeyDisplay },
            requestMacUnlock: requestMacUnlock,
            changeVisibility: { lifecycle.controller?.setVisible($0) },
            changeHotKey: { lifecycle.changeHotKey($0) },
            changeLogin: { lifecycle.setLaunchAtLogin($0) })
    }
    private var preview: BarState {
        let current = player.audioManager.currentItem
        return MacMenuBarPreview.state(hasCurrent: current != nil, playing: player.isPlaying,
            buffering: player.isBuffering, playbackError: player.errorMessage != nil,
            syncAttention: podcast.lastSyncError != nil, title: current?.title ?? "",
            position: player.currentPosition, duration: player.currentDuration, settings: settings.menuBarSettings)
    }
    private func binding<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(get: { settings.menuBarAppearance[keyPath: keyPath] }, set: {
            guard gate.isMacUnlocked else { return }
            var value = settings.menuBarAppearance
            value[keyPath: keyPath] = $0
            settings.menuBarAppearance = value
        })
    }
    var body: some View {
        Section {
            HStack {
                Spacer()
                BarPreview(state: preview)
                Spacer()
            }
            Text(String(localized: "menuBar.preview", defaultValue: "Live preview"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityHint(String(localized: "menuBar.previewHint", defaultValue: "Reflects the current episode and your menu bar choices."))
        }
        if gate.isMacUnlocked {
            visibilitySection
            presetSection
            titleSection
            timeSection
            extrasSection
            shortcutSection
        } else {
            Section {
                Text(String(localized: "menuBar.locked", defaultValue: "Unlock the menu bar player to control your listening from the menu bar."))
                Button(String(localized: "menuBar.unlock", defaultValue: "Unlock Menu Bar")) { actions.unlock() }
                    .accessibilityLabel(String(localized: "menuBar.unlock", defaultValue: "Unlock Menu Bar"))
                    .accessibilityHint(String(localized: "menuBar.unlockHint", defaultValue: "View or restore your Mac Extras purchase."))
            }
        }
    }
    private var visibilitySection: some View {
        Section {
            Toggle(String(localized: "menuBar.show", defaultValue: "Show in menu bar"), isOn: Binding(get: { actions.isVisible }, set: { actions.setVisible($0) }))
                .accessibilityLabel(String(localized: "menuBar.show", defaultValue: "Show in menu bar"))
                .accessibilityHint(String(localized: "menuBar.showHint", defaultValue: "Shows or removes the YourPods player in the menu bar."))
                .disabled(lifecycle.controller == nil)
        }
    }
    private var presetSection: some View {
        Section {
            Text(String(localized: "menuBar.presets", defaultValue: "Bar preset"))
            HStack {
                ForEach(BarPreset.allCases, id: \.self) { preset in
                    Button(preset.displayName) {
                        settings.menuBarAppearance = settings.menuBarAppearance.applying(preset)
                    }
                    .help(preset.summary)
                    .accessibilityLabel(String(localized: "menuBar.presets", defaultValue: "Bar preset") + ": " + preset.displayName)
                    .accessibilityHint(String(localized: "menuBar.presetsHint", defaultValue: "Changes the title, time and animated elements together."))
                    .accessibilityAddTraits(settings.menuBarAppearance.preset == preset ? .isSelected : [])
                }
            }
        }
    }
    private var titleSection: some View {
        Section {
            Picker(String(localized: "menuBar.titleMode", defaultValue: "Episode title"), selection: binding(\.titleMode)) {
                Text(String(localized: "menuBar.scroll", defaultValue: "Scrolling")).tag(TitleMode.scroll)
                Text(String(localized: "menuBar.fixed", defaultValue: "Fixed")).tag(TitleMode.static)
                Text(String(localized: "menuBar.hidden", defaultValue: "Hidden")).tag(TitleMode.hidden)
            }
                .accessibilityLabel(String(localized: "menuBar.titleMode", defaultValue: "Episode title"))
                .accessibilityHint(String(localized: "menuBar.titleModeHint", defaultValue: "Chooses whether the episode title scrolls, stays fixed or is hidden."))
            Picker(String(localized: "menuBar.scrollExtent", defaultValue: "Title scrolling"), selection: binding(\.titleScrollExtent)) {
                Text(String(localized: "menuBar.brief", defaultValue: "Briefly")).tag(TitleScrollExtent.passes)
                Text(String(localized: "menuBar.hover", defaultValue: "On hover")).tag(TitleScrollExtent.hover)
                Text(String(localized: "menuBar.always", defaultValue: "Always")).tag(TitleScrollExtent.always)
            }
                .accessibilityLabel(String(localized: "menuBar.scrollExtent", defaultValue: "Title scrolling"))
                .accessibilityHint(String(localized: "menuBar.scrollExtentHint", defaultValue: "Chooses when the title moves."))
            Stepper(value: binding(\.titleScrollSpeed), in: 5...200, step: 5) {
                HStack { Text(String(localized: "menuBar.scrollSpeed", defaultValue: "Scroll speed")); Spacer(); Text(settings.menuBarAppearance.titleScrollSpeed, format: .number) }
            }
                .accessibilityLabel(String(localized: "menuBar.scrollSpeed", defaultValue: "Scroll speed"))
                .accessibilityHint(String(localized: "menuBar.scrollSpeedHint", defaultValue: "Adjusts the title movement in points per second."))
            Picker(String(localized: "menuBar.fontSize", defaultValue: "Title font size"), selection: binding(\.titleFontSize)) {
                Text(0, format: .number).tag(0.0)
                ForEach(9...18, id: \.self) { Text($0, format: .number).tag(Double($0)) }
            }
                .accessibilityLabel(String(localized: "menuBar.fontSize", defaultValue: "Title font size"))
                .accessibilityHint(String(localized: "menuBar.fontSizeHint", defaultValue: "Adjusts the title size. Zero uses the system size."))
            Stepper(value: binding(\.maxWidth), in: 80...480, step: 10) {
                HStack { Text(String(localized: "menuBar.maxWidth", defaultValue: "Maximum bar width")); Spacer(); Text(settings.menuBarAppearance.maxWidth, format: .number) }
            }
                .accessibilityLabel(String(localized: "menuBar.maxWidth", defaultValue: "Maximum bar width"))
                .accessibilityHint(String(localized: "menuBar.maxWidthHint", defaultValue: "Limits how much menu bar space the player uses."))
        }
    }
    private var timeSection: some View {
        Section {
            Picker(String(localized: "menuBar.time", defaultValue: "Time display"), selection: binding(\.timeDisplay)) {
                ForEach(TimeDisplay.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
                .accessibilityLabel(String(localized: "menuBar.time", defaultValue: "Time display"))
                .accessibilityHint(String(localized: "menuBar.timeHint", defaultValue: "Chooses elapsed, remaining or total episode time."))
            Picker(String(localized: "menuBar.timeEdge", defaultValue: "Time position"), selection: binding(\.timePosition)) {
                ForEach(BarEdge.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
                .accessibilityLabel(String(localized: "menuBar.timeEdge", defaultValue: "Time position"))
                .accessibilityHint(String(localized: "menuBar.timeEdgeHint", defaultValue: "Places the time on the left or right of the title."))
        }
    }
    private var extrasSection: some View {
        Section {
            Toggle(String(localized: "menuBar.chomper", defaultValue: "Animated play glyph"), isOn: binding(\.showChomper))
                .accessibilityLabel(String(localized: "menuBar.chomper", defaultValue: "Animated play glyph"))
                .accessibilityHint(String(localized: "menuBar.chomperHint", defaultValue: "Shows an animated glyph while an episode plays."))
            Toggle(String(localized: "menuBar.visualizer", defaultValue: "Show visualizer"), isOn: binding(\.showVisualizer))
                .accessibilityLabel(String(localized: "menuBar.visualizer", defaultValue: "Show visualizer"))
                .accessibilityHint(String(localized: "menuBar.visualizerHint", defaultValue: "Shows decorative moving bars while an episode plays."))
            Picker(String(localized: "menuBar.visualizerEdge", defaultValue: "Visualizer position"), selection: binding(\.visualizerPosition)) {
                ForEach(BarEdge.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
                .accessibilityLabel(String(localized: "menuBar.visualizerEdge", defaultValue: "Visualizer position"))
                .accessibilityHint(String(localized: "menuBar.visualizerEdgeHint", defaultValue: "Places the visualizer on the left or right of the title."))
            Picker(String(localized: "menuBar.motion", defaultValue: "Visualizer motion"), selection: binding(\.visualizerMotion)) {
                Text(String(localized: "menuBar.brief", defaultValue: "Briefly")).tag(VisualizerMotion.brief)
                Text(String(localized: "menuBar.hover", defaultValue: "On hover")).tag(VisualizerMotion.hover)
                Text(String(localized: "menuBar.always", defaultValue: "Always")).tag(VisualizerMotion.always)
            }
                .accessibilityLabel(String(localized: "menuBar.motion", defaultValue: "Visualizer motion"))
                .accessibilityHint(String(localized: "menuBar.motionHint", defaultValue: "Chooses when the decorative bars move."))
            Stepper(value: binding(\.visualizerBars), in: 3...24, step: 1) {
                HStack { Text(String(localized: "menuBar.barCount", defaultValue: "Visualizer bars")); Spacer(); Text(settings.menuBarAppearance.visualizerBars, format: .number) }
            }
                .accessibilityLabel(String(localized: "menuBar.barCount", defaultValue: "Visualizer bars"))
                .accessibilityHint(String(localized: "menuBar.barCountHint", defaultValue: "Adjusts the number of decorative bars."))
            Stepper(value: binding(\.visualizerBarThickness), in: 2...6, step: 1) {
                HStack { Text(String(localized: "menuBar.barThickness", defaultValue: "Visualizer thickness")); Spacer(); Text(settings.menuBarAppearance.visualizerBarThickness, format: .number) }
            }
                .accessibilityLabel(String(localized: "menuBar.barThickness", defaultValue: "Visualizer thickness"))
                .accessibilityHint(String(localized: "menuBar.barThicknessHint", defaultValue: "Adjusts the width of each decorative bar."))
        }
    }
    private func refreshLoginStatus() { loginStatus = lifecycle.launchAtLoginStatus }
    private var shortcutSection: some View {
        Section {
            HStack {
                Text(String(localized: "menuBar.shortcut", defaultValue: "Global shortcut"))
                Spacer()
                MenuBarHotKeyRecorder(display: actions.shortcut) { error = actions.record($0) }
            }
            Toggle(String(localized: "menuBar.login", defaultValue: "Launch at Login"), isOn: Binding(get: { actions.launchAtLogin }, set: {
                let changed = actions.setLaunchAtLogin($0)
                refreshLoginStatus()
                // Pending approval has its own standing message and button below; other failures get the generic text.
                error = changed || loginStatus == .requiresApproval ? nil : String(localized: "menuBar.loginFailed", defaultValue: "Launch at Login could not be changed. Try again in System Settings.")
            }))
                .accessibilityLabel(String(localized: "menuBar.login", defaultValue: "Launch at Login"))
                .accessibilityHint(String(localized: "menuBar.loginHint", defaultValue: "Opens YourPods when you sign in to your Mac."))
                .onAppear { refreshLoginStatus() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                    .receive(on: DispatchQueue.main)) { _ in refreshLoginStatus() }
            if loginStatus == .requiresApproval {
                Text(String(localized: "menuBar.loginNeedsApproval", defaultValue: "To launch at login, allow YourPods in System Settings."))
                    .foregroundStyle(.secondary)
                Button(String(localized: "menuBar.loginOpenSettings", defaultValue: "Open System Settings")) { lifecycle.openLoginItemsSettings() }
                    .accessibilityLabel(String(localized: "menuBar.loginOpenSettings", defaultValue: "Open System Settings"))
                    .accessibilityHint(String(localized: "menuBar.loginOpenSettingsHint", defaultValue: "Opens Login Items & Extensions in System Settings, where you can allow YourPods to open when you sign in."))
            }
            if let error { Text(error).foregroundStyle(.red).accessibilityAddTraits(.updatesFrequently) }
        }
    }
}

/// A first-responder control captures only its own key events. Carbon remains app-owned.
struct MenuBarHotKeyRecorder: NSViewRepresentable {
    let display: String?
    let record: (HotKeyChord) -> Void
    nonisolated static func recordedChord(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> HotKeyChord? {
        let chord = HotKeyChord(keyCode: keyCode, modifiers: modifiers.intersection([.control, .option, .shift, .command]))
        return keyCode == 53 && chord.significantModifiers.isEmpty ? nil : chord
    }
    func makeNSView(context: Context) -> RecorderButton { RecorderButton() }
    func updateNSView(_ view: RecorderButton, context: Context) {
        view.display = display
        view.record = record
        view.refreshTitle()
    }
    final class RecorderButton: NSButton {
        var display: String?
        var record: ((HotKeyChord) -> Void)?
        private(set) var isRecording = false
        override var acceptsFirstResponder: Bool { true }
        init() {
            super.init(frame: .zero)
            bezelStyle = .rounded
            target = self; action = #selector(beginRecording)
            setAccessibilityLabel(String(localized: "menuBar.shortcut", defaultValue: "Global shortcut"))
            setAccessibilityHelp(String(localized: "menuBar.shortcutHint", defaultValue: "Click, then press a key with Control or Command to open the player."))
        }
        required init?(coder: NSCoder) { nil }
        @objc func beginRecording() {
            guard window?.makeFirstResponder(self) == true else { return }
            isRecording = true
            refreshTitle()
        }
        func refreshTitle() {
            title = isRecording ? String(localized: "menuBar.recording", defaultValue: "Press a shortcut. Escape cancels.") : display ?? String(localized: "menuBar.noShortcut", defaultValue: "No shortcut registered")
            setAccessibilityValue(title)
        }
        override func resignFirstResponder() -> Bool {
            isRecording = false
            refreshTitle()
            return super.resignFirstResponder()
        }
        override func keyDown(with event: NSEvent) {
            guard isRecording else { super.keyDown(with: event); return }
            isRecording = false
            if let chord = MenuBarHotKeyRecorder.recordedChord(keyCode: event.keyCode, modifiers: event.modifierFlags) { record?(chord) }
            refreshTitle()
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard isRecording, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
            keyDown(with: event)
            return true
        }
        override func accessibilityPerformPress() -> Bool { beginRecording(); return isRecording }
    }
}

struct MacMenuBarDiscoveryHint: View {
    let heldShortcut: String?
    let dismiss: () -> Void
    var body: some View {
        HStack {
            Text(MacMenuBarDiscovery.message(heldShortcut: heldShortcut))
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "menuBar.discovery.dismiss", defaultValue: "Dismiss menu bar tip"))
                .accessibilityHint(String(localized: "menuBar.discovery.dismissHint", defaultValue: "Hides this tip. It will not appear again."))
                .macTooltip(String(localized: "menuBar.discovery.dismiss", defaultValue: "Dismiss menu bar tip"))
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding()
    }
}
#endif
