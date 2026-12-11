// YourPods/YourPods/State/PodcastManager+Import.swift
import Foundation
import os

private let importLogger = Logger(subsystem: "com.yourpods", category: "import")

extension PodcastManager: ImportLibrary {

    func subscribedFeedURLs() -> Set<String> {
        Set(subscriptions.map(\.url))
    }

    func subscribedPodcastGuids() -> Set<String> {
        Set(subscriptions.compactMap(\.podcastGuid))
    }

    func addImportedPodcast(_ payload: NewPodcastPayload, credentials: FeedCredentials?,
                            settings: PodcastSettings?, groupName: String?) async -> Bool {
        let url = payload.url
        guard !Task.isCancelled else { return false }
        guard !subscriptions.contains(where: { $0.url == url }) else { return true }
        let profileAtStart = activeProfileId

        // Before the save, so a sync running mid-import reads this as a local add.
        addPendingSubscriptionAdd(url)
        if let credentials {
            let saved = KeychainHelper.shared.saveFeedCredentials(username: credentials.username,
                                                                  password: credentials.password, forPodcastUrl: url)
            if !saved {
                importLogger.error("Import: a protected show's password couldn't be saved to the Keychain")
            }
        }
        var payload = payload
        payload.feedUsername = credentials?.username

        #if DEBUG
        importPersistHook?()
        #endif
        let inserted = await syncStore.persistNewPodcasts([payload]).contains(url)
        let stored = inserted ? true : await syncStore.hasPodcast(url: url)

        guard activeProfileId == profileAtStart else {
            importLogger.info("Import: the profile changed while a show was being added; leaving it")
            // The profile the add was recorded for never links the show, so its next sync must not push it.
            clearPendingSubscriptionAdd(url, forProfileId: profileAtStart ?? "global")
            // A row this persist inserted belongs to no profile, and with no row at all (a declined or cancelled persist) there
            // is no show either; the password written above belongs to nothing. A row that already existed keeps its credential.
            if credentials != nil, inserted || !stored {
                KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url)
            }
            return false
        }
        guard stored else {
            clearPendingSubscriptionAdd(url)    // nothing was stored, so there is no add to send
            // No row exists for this address, so the password written above belongs to nothing. (A row another
            // profile already has keeps the credential: it is the same show.)
            if credentials != nil {
                KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url)
            }
            return false
        }
        // A row another profile already has is associated, not dropped.
        associateWithCurrentProfile(url: url)
        // Only now that the row is known stored: an import that stores nothing keeps a removal still owed.
        clearPendingSubscriptionRemoval(url)
        // A new row joins the library on its own. A row another profile has, or no profile at all, takes the whole reload.
        if inserted, activeProfileId != nil {
            joinInsertedPodcast(url: url)
        } else {
            reconcileAfterBackgroundWrites()
        }

        guard inserted, !Task.isCancelled else { return true }
        guard let podcast = subscriptions.first(where: { $0.url == url }) else {
            importLogger.error("Import: an added show wasn't found after the library reloaded; its settings and folder were skipped")
            return true
        }
        var changed = false
        if let settings, settings.hasOverrides {
            var merged = settings
            // Keep the cut-off the persist just set, or the whole back catalogue would count as new.
            merged.markedPlayedBefore = podcast.effectiveSettings.markedPlayedBefore
            podcast.settings = merged
            changed = true
        }
        let folderSaved = fileNewPodcast(podcast, inFolder: groupName)
        // Filing also saves any settings applied above; save them alone if no folder was written.
        if changed && !folderSaved {
            do {
                try saveContext()
            } catch {
                importLogger.error("Import: a show's settings couldn't be saved: \(error.localizedDescription, privacy: .private)")
            }
        }
        if settingsManager?.autoHideOldEpisodes == true {
            // Hides are recorded pending; the end-of-import sync's drain sends them.
            // An episode the listener has started, played or starred is spared.
            autoHideOldEpisodes(for: podcast, keepRecent: settingsManager?.autoHideKeepRecentCount ?? 3,
                                pushToServer: false, sparingListenerState: true)
        }
        return true
    }

    func syncAfterImport() async {
        episodeActionSync.writeHeldPendingHiddenPushes()    // kept even when the sync below doesn't run
        guard let playerManager, let downloadManager, let settingsManager else {
            importLogger.error("Import: the app's managers aren't wired; skipping the end-of-import sync")
            return
        }
        let strategy = settingsManager.syncConflictStrategy
        let conflicts = await refreshAndSync(playerManager: playerManager, downloadManager: downloadManager,
                                             settingsManager: settingsManager, strategy: strategy)
        playerManager.deliverConflicts(conflicts, strategy: strategy)
    }
}
