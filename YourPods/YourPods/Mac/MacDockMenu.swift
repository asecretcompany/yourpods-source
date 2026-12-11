// YourPods/YourPods/Mac/MacDockMenu.swift
import AppKit

/// The Dock icon's menu: Play/Pause, Skip Back, Skip Forward and Next Episode. These
/// are the Controls menu's actions, run through `PlaybackMenuCommand`, and an item that can't act
/// right now is disabled.
@MainActor
enum MacDockMenu {
    /// The commands the Dock offers, in order. An item's `tag` is its index here.
    static let commands: [PlaybackMenuCommand] = [.playPause, .skipBack, .skipForward, .nextEpisode]

    /// Builds the Dock menu for the current playback state. Each item carries its index in
    /// `commands` as its `tag`, sends `action` to `target`, and is enabled only if that command can
    /// act in `state`. Play/Pause is titled for what it will do, given `isPlaying`.
    static func make(state: PlaybackMenuCommand.State, isPlaying: Bool, target: AnyObject, action: Selector) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, command) in commands.enumerated() {
            let item = NSMenuItem(title: title(for: command, isPlaying: isPlaying), action: action, keyEquivalent: "")
            item.target = target
            item.tag = index
            item.isEnabled = command.isEnabled(in: state)
            if let symbol = symbolName(for: command, isPlaying: isPlaying),
               let image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.title) {
                image.isTemplate = true
                item.image = image
                if #available(macOS 27.0, *) {
                    item.preferredImageVisibility = .visible
                }
            }
            menu.addItem(item)
        }
        return menu
    }

    /// Dock images describe the action; skip symbols do not assume the listener's intervals.
    static func symbolName(for command: PlaybackMenuCommand, isPlaying: Bool) -> String? {
        switch command {
        case .playPause:   return isPlaying ? "pause" : "play"
        case .skipBack:    return "gobackward"
        case .skipForward: return "goforward"
        case .nextEpisode: return "forward.end"
        case .slower, .faster: return nil
        }
    }

    /// The title every Mac menu shows for a command. Play/Pause names what it will do.
    static func title(for command: PlaybackMenuCommand, isPlaying: Bool) -> String {
        switch command {
        case .playPause:   return isPlaying ? String(localized: "Pause") : String(localized: "Play")
        case .skipBack:    return String(localized: "Skip Back")
        case .skipForward: return String(localized: "Skip Forward")
        case .nextEpisode: return String(localized: "Next Episode")
        case .slower:      return String(localized: "Slower")
        case .faster:      return String(localized: "Faster")
        }
    }
}
