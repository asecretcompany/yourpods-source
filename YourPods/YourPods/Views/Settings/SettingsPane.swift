// YourPods/YourPods/Views/Settings/SettingsPane.swift
import Foundation

/// Which part of Settings a `SettingsView` shows. iPhone and iPad open on a list of `phoneCategories` plus About, one
/// screen each. The Mac's Settings window (⌘,) shows one pane per tab. Menu Bar is
/// Mac-only; Apple Watch & CarPlay (`devices`) is iPhone and iPad only; About is its own row on the
/// phone and part of General on the Mac. YourPods Ultra follows Notifications, as the web's category does, and is listed only while the
/// Ultra store's flag is on (`visiblePhoneCategories`, `visibleMacTabs`).
enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case all, general, playback, translation, menuBar, localAgentAccess, syncAndAccount, notifications, ultra, advanced, transcription, devices, about

    var id: String { rawValue }

    /// The Mac Settings window's tabs, in order.
    static let macTabs: [SettingsPane] = [.general, .playback, .translation, .menuBar, .localAgentAccess, .syncAndAccount, .notifications, .ultra, .advanced, .transcription]

    /// The rows on the first Settings screen of iPhone and iPad, in order. About follows in its own section.
    static let phoneCategories: [SettingsPane] = [.general, .playback, .translation, .transcription, .syncAndAccount, .notifications, .ultra, .devices, .advanced]

    /// Whether this pane shows the sections that belong to `section`, on this platform.
    func shows(_ section: SettingsPane) -> Bool {
        #if os(macOS)
        shows(section, onMac: true)
        #else
        shows(section, onMac: false)
        #endif
    }

    /// Whether this pane shows the sections that belong to `section`. On the Mac, General also holds About.
    func shows(_ section: SettingsPane, onMac: Bool) -> Bool {
        switch section {
        case .menuBar, .localAgentAccess, .transcription: self == section
        case .about: self == .all || self == .about || (onMac && self == .general)
        default: self == .all || self == section
        }
    }

    var title: String {
        switch self {
        case .all:            return String(localized: "Settings")
        case .general:        return String(localized: "General")
        case .playback:       return String(localized: "Playback")
        case .translation:    return String(localized: "settings.pane.translation", defaultValue: "Translation",
                                                comment: "Settings category: what language Translate makes, and Always translate. Not About's Language & Translation, which is about the app's own words.")
        case .menuBar:        return String(localized: "menuBar.title", defaultValue: "Menu Bar")
        case .localAgentAccess: return String(localized: "agentAccess.title", defaultValue: "Local Agent Access")
        case .syncAndAccount: return String(localized: "Sync & Account")
        case .notifications:  return String(localized: "Notifications")
        case .ultra:          return UltraPageCopy.name
        case .advanced:       return String(localized: "Advanced")
        case .transcription:  return String(localized: "transcription.title", defaultValue: "Transcription")
        case .devices:        return String(localized: "settings.pane.devices", defaultValue: "Apple Watch & CarPlay",
                                                comment: "Row on the first Settings screen of iPhone and iPad that opens the Apple Watch and CarPlay settings. Apple Watch and CarPlay are Apple product names: keep them untranslated.")
        case .about:          return String(localized: "About")
        }
    }

    var systemImage: String {
        switch self {
        case .all, .general:  return "gearshape"
        case .playback:       return "play.circle"
        case .translation:    return "translate"
        case .menuBar:        return "menubar.rectangle"
        case .localAgentAccess: return "network"
        case .syncAndAccount: return "arrow.triangle.2.circlepath"
        case .notifications:  return "bell.badge"
        case .ultra:          return "sparkles"
        case .advanced:       return "slider.horizontal.3"
        case .transcription:  return "waveform"
        case .devices:        return "applewatch"
        case .about:          return "info.circle"
        }
    }
}

extension SettingsPane {
    /// The rows on the first Settings screen of iPhone and iPad. The YourPods Ultra row is there only while Ultra is on, because
    /// `phoneCategories` holds it for everyone and an account without Ultra would get an empty pane.
    static func visiblePhoneCategories(ultraEnabled: Bool) -> [SettingsPane] {
        phoneCategories.filter { $0 != .ultra || ultraEnabled }
    }

    /// The Mac Settings window's tabs: Transcription only with a transcript provider, YourPods Ultra only while Ultra is on. There is no
    /// default for either argument, so a caller that forgets one fails to compile instead of hiding a tab.
    static func visibleMacTabs(transcriptProviderAvailable: Bool, ultraEnabled: Bool) -> [SettingsPane] {
        macTabs.filter { ($0 != .transcription || transcriptProviderAvailable) && ($0 != .ultra || ultraEnabled) }
    }
}
