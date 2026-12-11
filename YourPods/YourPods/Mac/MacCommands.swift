// YourPods/YourPods/Mac/MacCommands.swift
import SwiftUI
import os

/// The Mac menu bar. Every action is also a menu item, so VoiceOver and Full Keyboard
/// Access reach it.
///
/// The keys follow Apple's Podcasts app
/// (https://support.apple.com/guide/podcasts/keyboard-shortcuts-podcd31cff4/mac). Next Episode
/// uses ⌘→ like Music. 26.10.1 adds Episode › Unlock with Ultra (⇧⌘U), Controls › Stop Moment / Stop Topic
/// (no key: ⌘. is the system's Cancel) and View › Ultra. The first two exist only while the account has Ultra,
/// and the menu learns that, the unlock card's press and the run's stop through focused values: it never
/// reads the Ultra store or the run player.
struct MacCommands: Commands {
    let player: PlayerManager
    let podcast: PodcastManager
    let settings: SettingsManager
    let downloads: DownloadManager
    let sleepTimer: SleepTimerManager
    let navigation: NavigationState
    let requests: MacMenuRequests

    @FocusedValue(\.focusedEpisode) private var focusedEpisode
    @FocusedValue(\.snapshotEpisodeActions) private var snapshotEpisodeActions
    @FocusedValue(\.ultraMenuEnabled) private var ultraMenuEnabled
    @FocusedValue(\.ultraUnlockCommand) private var ultraUnlockCommand
    @FocusedValue(\.ultraStopCommand) private var ultraStopCommand
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    private static let destinationKeys: [KeyEquivalent] = ["1", "2", "3", "4", "5", "6", "7", "8", "9"]

    var body: some Commands {
        // One main window.
        CommandGroup(replacing: .newItem) { }

        CommandGroup(replacing: .importExport) {
            Button("Import Podcasts…") { requests.isImportingOPML = true }
            Button("Export OPML…") {
                requests.opmlExportURL = OPMLTransfer.writeExportFile(podcastManager: podcast, settings: settings)
            }
        }

        CommandGroup(after: .textEditing) {
            Button("Find") { navigation.requestLibrarySearch() }
                .keyboardShortcut("f")
            Button("Transcript Search") { openTranscriptSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Button(String(localized: "captions.title", defaultValue: "Live Captions")) {
                openWindow(id: "live-captions")
            }
        }

        CommandGroup(after: .sidebar) {
            Button("Refresh") { refresh() }
                .keyboardShortcut("r")
                .disabled(podcast.isRefreshing || podcast.isSyncing)
            Divider()
            let destinations = Array(navigation.visibleDestinations.prefix(9))
            ForEach(Array(destinations.enumerated()), id: \.element) { index, destination in
                Button { navigation.go(to: destination) } label: { Text(destination.title) }
                    .keyboardShortcut(Self.destinationKeys[index])
            }
        }

        CommandMenu("Controls") {
            let state = PlaybackMenuCommand.state(of: player)
            control(.playPause, state: state)
                .keyboardShortcut(.space, modifiers: [])
            Divider()
            control(.skipBack, state: state)
                .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
            control(.skipForward, state: state)
                .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
            control(.nextEpisode, state: state)
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Divider()
            control(.faster, state: state)
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            control(.slower, state: state)
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            Button("Open Player") { navigation.openPlayer() }
                .keyboardShortcut("l")
                .disabled(!state.hasCurrentEpisode)
            Divider()
            Menu("Sleep Timer") {
                ForEach(SleepTimerManager.presets, id: \.self) { minutes in
                    Button("\(minutes) min") { sleepTimer.start(minutes: minutes) }
                }
                Button("DriftOff Mode") { sleepTimer.startEndOfEpisode() }
                    .disabled(state.runOwnsPlayer)
                Divider()
                Button("Cancel Timer") { sleepTimer.cancelByUser() }
                    .disabled(!sleepTimer.isActive && !sleepTimer.stopAfterCurrentEpisode)
            }
            if ultraMenuEnabled == true {
                Divider()
                Button(ultraStopCommand?.kind == .topic ? UltraPageCopy.stopTopic : UltraPageCopy.stopMoment) {
                    ultraStopCommand?.perform()
                }
                .disabled(ultraStopCommand == nil)
            }
        }

        CommandMenu("Episode") {
            Button("Play Next") {
                SnapshotEpisodeActions.route(.playNext, snapshot: snapshotEpisodeActions) {
                    if let episode = focusedEpisode { player.addToQueue(episode, playNext: true) }
                }
            }
            .disabled(snapshotEpisodeActions.map { !$0.isAvailable } ?? (focusedEpisode == nil))
            Button("Add to Queue") {
                SnapshotEpisodeActions.route(.addToQueue, snapshot: snapshotEpisodeActions) {
                    if let episode = focusedEpisode { player.addToQueue(episode) }
                }
            }
            .disabled(snapshotEpisodeActions.map { !$0.isAvailable } ?? (focusedEpisode == nil))
            Button("Mark as Played") {
                SnapshotEpisodeActions.route(.markPlayed, snapshot: snapshotEpisodeActions) {
                    if let episode = focusedEpisode {
                        EpisodeDetailSheetHelper.markPlayed(episode, player: player, podcast: podcast)
                    }
                }
            }
            .disabled(snapshotEpisodeActions.map { !$0.isAvailable } ?? (focusedEpisode == nil))
            Divider()
            // No key equivalent: an export gets no shortcut by convention.
            Button(EpisodeExportCopy.macMenuTitle) {
                guard let episode = focusedEpisode else {
                    Logger(subsystem: "com.yourpods", category: "export").debug("⟦EXPORT⟧ Export as Markdown… chosen with no focused episode")
                    return
                }
                requests.exportEpisode = EpisodeSheetItem(episode: episode)
            }
            .disabled(snapshotEpisodeActions.map { !$0.isAvailable } ?? (focusedEpisode == nil))
            if ultraMenuEnabled == true {
                Divider()
                Button(UltraCardCopy.unlockTitle) { ultraUnlockCommand?.perform() }
                    .disabled(ultraUnlockCommand == nil)
                    .keyboardShortcut("u", modifiers: [.command, .shift])
            }
        }

        CommandGroup(replacing: .help) {
            Button("YourPods Support") { openURL(AppURLs.support) }
        }
    }

    /// One Controls item: its title names what it will do, and it is disabled when it can't act.
    private func control(_ command: PlaybackMenuCommand, state: PlaybackMenuCommand.State) -> some View {
        Button(MacDockMenu.title(for: command, isPlaying: player.isPlaying)) {
            command.perform(player: player, settings: settings)
        }
        .disabled(!command.isEnabled(in: state))
    }

    private func refresh() {
        Task {
            await AllRecentEpisodesView.performRefreshAndSync(
                podcastManager: podcast, playerManager: player,
                downloadManager: downloads, settingsManager: settings)
        }
    }

    private func openTranscriptSearch() { openWindow(id: "transcript-search") }
}
