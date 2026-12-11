import AppIntents
import Foundation

// MARK: - Queue & library verbs

struct CheckForNewEpisodesIntent: AppIntent {
    static let title: LocalizedStringResource = "Check for New Episodes"
    static let description = IntentDescription("Refresh your podcasts and sync, then report how many new episodes arrived.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Check for new episodes") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.checkForNewEpisodes)
        return .result(dialog: outcome.dialogValue)
    }
}

struct DownloadQueueIntent: AppIntent {
    static let title: LocalizedStringResource = "Download My Queue"
    static let description = IntentDescription("Download every episode currently in your queue.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Download all episodes in my queue") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.downloadQueue)
        return .result(dialog: outcome.dialogValue)
    }
}

struct DownloadLatestIntent: AppIntent {
    static let title: LocalizedStringResource = "Download Latest Episode"
    static let description = IntentDescription("Download the latest episode of a podcast from your library.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Download the latest episode of \(\.$podcast)")
    }

    @Parameter(title: "Podcast")
    var podcast: PodcastEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.downloadLatest(feedUrl: podcast.id))
        return .result(dialog: outcome.dialogValue)
    }
}

struct MarkPlayedAndPlayNextIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Mark Played and Play Next"
    static let description = IntentDescription("Mark the current episode played and play the next one in your queue.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Mark the current episode played and play the next") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.markPlayedAndPlayNext)
        return .result(dialog: outcome.dialogValue)
    }
}

struct ClearQueueIntent: AppIntent {
    static let title: LocalizedStringResource = "Clear Queue"
    static let description = IntentDescription("Remove every episode from your Up Next queue.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Clear my queue") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try await requestConfirmation(
            dialog: "This removes every episode from your queue. Continue?")
        let outcome = await SiriIntentBridge.shared.perform(.clearQueue)
        return .result(dialog: outcome.dialogValue)
    }
}
