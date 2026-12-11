import AppIntents
import Foundation

struct BookmarkMomentIntent: AppIntent {
    static let title: LocalizedStringResource = "Bookmark This Moment"
    static let description = IntentDescription("Save a timestamped note on the episode you're listening to — hands-free.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary {
        Summary("Bookmark the current moment") {
            \.$note
        }
    }

    @Parameter(title: "Note", description: "Optional note text", default: nil)
    var note: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.bookmarkCurrentMoment(note: note))
        return .result(dialog: outcome.dialogValue)
    }
}

struct GetShareLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Share Link"
    static let description = IntentDescription("Returns a share link to the current episode at the current timestamp.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Get a share link for the current moment") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<URL> & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.getShareLink)
        guard case .url(let url, let dialog) = outcome else {
            throw SiriIntentError(message: outcome.spokenDialog)
        }
        return .result(value: url, dialog: IntentDialog(stringLiteral: dialog))
    }
}

/// Convenience composition: same as GetShareLinkIntent but titled for the
/// gallery's "share what I'm listening to" mental model.
struct ShareCurrentEpisodeIntent: AppIntent {
    static let title: LocalizedStringResource = "Share What I'm Listening To"
    static let description = IntentDescription("Returns a timestamped link to the current episode, ready to send.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.background] }
    static var parameterSummary: some ParameterSummary { Summary("Share the current episode") }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<URL> & ProvidesDialog {
        let outcome = await SiriIntentBridge.shared.perform(.getShareLink)
        guard case .url(let url, let dialog) = outcome else {
            throw SiriIntentError(message: outcome.spokenDialog)
        }
        return .result(value: url, dialog: IntentDialog(stringLiteral: dialog))
    }
}

struct OpenPodcastIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Podcast"
    static let description = IntentDescription("Open a podcast's page in YourPods.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.foreground(.immediate)] }
    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$podcast) in YourPods")
    }

    @Parameter(title: "Podcast")
    var podcast: PodcastEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await SiriIntentBridge.shared.perform(.openPodcast(feedUrl: podcast.id))
        return .result()
    }
}

struct OpenQueueIntent: AppIntent {
    static let title: LocalizedStringResource = "Open My Queue"
    static let description = IntentDescription("Open the Up Next queue in YourPods.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.foreground(.immediate)] }
    static var parameterSummary: some ParameterSummary { Summary("Open my queue in YourPods") }

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await SiriIntentBridge.shared.perform(.openQueue)
        return .result()
    }
}

/// The import's Shortcuts action. An Apple Podcasts Shortcut lists the user's
/// shows and passes their links here. The app opens on the import's review, and nothing is added until the
/// user taps Add. No App Shortcut phrase: `YourPodsShortcuts` already declares 10, the system maximum.
struct ImportPodcastsIntent: AppIntent {
    static let title: LocalizedStringResource = "Import Podcasts"
    static let description = IntentDescription("Review a list of podcast links in YourPods, then add the ones you want.")
    @available(macOS 26, iOS 26, *)
    static var supportedModes: IntentModes { [.foreground(.immediate)] }
    static var parameterSummary: some ParameterSummary {
        Summary("Import \(\.$links) into YourPods")
    }

    @Parameter(title: "Links")
    var links: [String]

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await SiriIntentBridge.shared.perform(.importPodcasts(links: links))
        return .result()
    }
}

// Preserve foreground dispatch before supportedModes became available.
@available(*, deprecated)
extension OpenPodcastIntent {
    static var openAppWhenRun: Bool { true }
}

@available(*, deprecated)
extension OpenQueueIntent {
    static var openAppWhenRun: Bool { true }
}

@available(*, deprecated)
extension ImportPodcastsIntent {
    static var openAppWhenRun: Bool { true }
}
