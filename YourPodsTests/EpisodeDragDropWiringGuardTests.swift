import XCTest
import SwiftData
import SwiftUI
@testable import YourPods

final class EpisodeDragDropWiringGuardTests: XCTestCase {
    private let base = "YourPods/YourPods/"
    private func code(_ source: String) -> String {
        String(SourceScanning.prepared(source).filter { !$0.isWhitespace })
    }
    private func block(_ anchor: String, in source: String, keepStrings: Bool = false, allPlatforms: Bool = false) -> String? {
        let chars = keepStrings || allPlatforms ? SourceScanning.masked(source, keepStrings: keepStrings) : SourceScanning.prepared(source)
        guard let start = SourceScanning.indices(of: anchor, in: chars).first,
              let open = chars[(start + anchor.count)...].firstIndex(of: "{"),
              let close = SourceScanning.matching(chars, open: open) else { return nil }
        return String(chars[(open + 1)..<close])
    }
    private func availability(_ source: String, anchor: String, native: String) -> [String] {
        guard let body = block(anchor, in: source) else { return ["\(anchor): modifier missing"] }
        let chars = Array(body)
        let marker = "#available(iOS 27, macOS 27, *)"
        guard let start = SourceScanning.indices(of: marker, in: chars).first,
              let open = chars[(start + marker.count)...].firstIndex(of: "{"),
              let close = SourceScanning.matching(chars, open: open),
              let legacy = block("else", in: String(chars[(close + 1)...])) else {
            return ["\(anchor): exact OS27 availability/fallback missing"]
        }
        let modern = String(chars[(open + 1)..<close])
        var errors: [String] = []
        if !code(modern).contains(native) { errors.append("\(anchor): native modifier missing") }
        if code(legacy) != "content" { errors.append("\(anchor): fallback must return unchanged content") }
        return errors
    }
    private func wrapperViolations(_ source: String) -> [String] {
        var errors = availability(source, anchor: "struct EpisodeDragSourceModifier", native: ".draggable(EpisodeDragPayload.self)")
        errors += availability(source, anchor: "struct EpisodeDropTargetModifier", native: ".dropDestination(for:EpisodeDragToken.self")
        let required = [
            "guardletstore,letsettings,letplayer,letpodcasts,letsource=source()",
            "EpisodeDragPreparation.eligible(source,currentID:player.audioManager.currentItem?.id,subscriptions:podcasts.subscriptions",
            "store.register(eligible,profileID:settings.activeProfileId)",
            "guardsession.localSession!=nilelse",
            "session.reorderDestination(for:QueueItem.self)",
            "case.before(letid)", "case.end:", "guardqueueIsEmpty()else", "receive(tokens,.end)"]
        let compact = code(source)
        for fragment in required where !compact.contains(fragment) { errors.append("wrapper safety missing: \(fragment)") }
        for prohibited in ["AVPlayer", "KeychainHelper", "FetchDescriptor", "ModelContext", ".onDrag", "CGPoint"] where compact.contains(prohibited) {
            errors.append("wrapper must not contain \(prohibited)")
        }
        // An eager register in body (outside the draggable closure) retains sources before a gesture.
        if let modern = block("#available(iOS 27, macOS 27, *)", in: source),
           let drag = block(".draggable(EpisodeDragPayload.self)", in: modern) {
            if !code(drag).contains("store.register(") { errors.append("register must run inside gesture payload closure") }
        }
        return errors
    }
    private let attachments: [(String, String, String)] = [
        ("Views/EpisodeRow.swift", "struct EpisodeRow", ".adaptiveEpisodeDragSource{.episode(episode)}"),
        ("Views/Home/RecentlyUpdatedSection.swift", "private func recentEpisodeButton", ".adaptiveEpisodeDragSource{.episode(episode)}"),
        ("Views/LibraryView.swift", "ForEach(displayResults, id: \\.episode.guid)", ".adaptiveEpisodeDragSource{.episode(result.episode)}"),
        ("Views/PodcastSearchView.swift", "private func previewEpisodeRow", ".adaptiveEpisodeDragSource{"),
        ("Views/Components/StoredFavoriteRow.swift", "struct StoredFavoriteEntryRow", ".adaptiveEpisodeDragSource{.favorite(guid:entry.id)}")]
    private func attachmentViolations(_ files: [String: String]) -> [String] {
        var errors: [String] = []
        for (file, anchor, fragment) in attachments {
            guard let scope = block(anchor, in: files[file] ?? "") else { errors.append("missing source scope: \(file)"); continue }
            let compact = code(scope)
            if !compact.contains(fragment) { errors.append("missing row source: \(file)") }
            if compact.components(separatedBy: ".adaptiveEpisodeDragSource").count != 2 { errors.append("attach exactly once: \(file)") }
        }
        let preview = code(block("private func previewEpisodeRow", in: files["Views/PodcastSearchView.swift"] ?? "") ?? "")
        if !preview.contains("episode.makeQueueItem(audioUrl:audioUrl,podcast:result)") { errors.append("preview drag must use existing canonical factory") }
        return errors
    }
    private func dropViolations(_ source: String) -> [String] {
        // Apple: a placement drop goes on the reorder container itself. On a Section it is the per-child
        // "drop onto this item" form, and on the Mac it claimed the rows' own reorder drag.
        let raw = SourceScanning.prepared(source)
        guard SourceScanning.indices(of: "ForEach(upcoming)", in: raw).first != nil,
              let drop = SourceScanning.indices(of: ".adaptiveEpisodeDropTarget", in: raw).first,
              let reorder = SourceScanning.indices(of: ".adaptiveReorderContainer(", in: raw).first,
              let reorderArgumentsClose = SourceScanning.matching(raw, open: reorder + ".adaptiveReorderContainer".count),
              let callbackOpen = raw[(reorderArgumentsClose + 1)...].firstIndex(of: "{"),
              let callbackClose = SourceScanning.matching(raw, open: callbackOpen),
              let container = SourceScanning.indices(of: ".miniPlayerScrollInset", in: raw).first else { return ["Up Next drop target missing"] }
        var errors: [String] = []
        if SourceScanning.skipSpaces(raw, callbackClose + 1) != drop || drop > container {
            errors.append("drop must attach directly to the Up Next reorder container")
        }
        if code(source).components(separatedBy: ".adaptiveEpisodeDropTarget").count != 2 { errors.append("one target only") }
        let tail = String(raw[drop..<container])
        for fragment in ["queueIsEmpty:{playerManager.audioManager.queue.isEmpty}", "store.consume(tokens,profileID:settingsManager.activeProfileId)", "playerManager.acceptEpisodeDrop(sources,before:destinationID)"] where !code(tail).contains(fragment) { errors.append("live drop boundary missing: \(fragment)") }
        if code(tail).components(separatedBy: "store.consume(").count != 2 || code(tail).components(separatedBy: "acceptEpisodeDrop(").count != 2 { errors.append("consume and dispatch exactly once") }
        for forbidden in ["addToQueue(", "replaceQueue(", "modelContext", "playEpisode(", "downloadEpisode(", "refreshAndSync("] where code(tail).contains(forbidden) { errors.append("drop must not write directly: \(forbidden)") }
        return errors
    }
    private func rootViolations(app: String, content: String) -> [String] {
        var errors: [String] = []
        let appCode = code(app), contentCode = code(content)
        if !appCode.contains("@StateprivatevarepisodeDragStore=EpisodeDragStore()") { errors.append("one app-owned store required") }
        if appCode.components(separatedBy: "EpisodeDragStore()").count != 2 { errors.append("store must be shared across windows") }
        if appCode.components(separatedBy: ".environment(\\.episodeDragStore,episodeDragStore)").count != 3 { errors.append("main and Settings roots must receive store") }
        if !contentCode.contains(".onChange(of:settingsManager.activeProfileId){episodeDragStore?.invalidate()}") { errors.append("profile changes must invalidate retained sessions") }
        for anchor in [".sheet(item: $nav.modalDestination)",
                       ".fullScreenCover(isPresented: $showOnboarding)",
                       ".sheet(isPresented: $showOnboarding)",
                       ".sheet(item: $nav.deepLinkEpisode)"] {
            // The shared prepared scanner intentionally drops iOS-only arms for Mac
            // guards. These roots must cover both platform presentations.
            guard let modal = block(anchor, in: content, allPlatforms: true),
                  code(modal).contains(".environment(\\.episodeDragStore,episodeDragStore)")
            else { errors.append("modal root must receive same store: \(anchor)"); continue }
        }
        return errors
    }
    private func load(_ file: String) throws -> String {
        let root = SourceScanning.repoRoot(from: #filePath)
        return try String(contentsOf: root.appendingPathComponent(base + file), encoding: .utf8)
    }
    func test_productionWrappersEnforceAvailabilityAndLocalLiveSession() throws {
        XCTAssertEqual(wrapperViolations(try load("Views/Components/EpisodeDragDrop.swift")), [])
    }
    func test_allActualEpisodeSourceFamiliesAreAttachedOnce() throws {
        let files = try Dictionary(uniqueKeysWithValues: attachments.map { ($0.0, try load($0.0)) })
        XCTAssertEqual(attachmentViolations(files), [])
    }
    func test_onlyUpNextConsumesThenDispatchesAgainstLiveState() throws {
        XCTAssertEqual(dropViolations(try load("Views/QueueView.swift")), [])
    }
    func test_allRootsShareStoreAndInvalidateOnProfileChanges() throws {
        XCTAssertEqual(rootViolations(app: try load("YourPodsApp.swift"), content: try load("Views/ContentView.swift")), [])
    }
    func test_dropControlsRejectCurrentSectionAndStaleOrDirectWrites() {
        let target = #"""
        .adaptiveEpisodeDropTarget(queueIsEmpty: { playerManager.audioManager.queue.isEmpty }) { tokens, destination in
            guard let sources = store.consume(tokens, profileID: settingsManager.activeProfileId) else { return }
            playerManager.acceptEpisodeDrop(sources, before: destinationID)
        }
        """#
        let nowPlaying = "List { Section(\"Now Playing\") { NowPlayingQueueRow() }"
        let upNext = "Section(\"Up Next\") { ForEach(upcoming) { UpNextQueueRow() } }"
        let reorder = ".listStyle(.plain).adaptiveReorderContainer(for: QueueItem.self, itemID: \\.id, isEnabled: true) { ids, destination in move(ids) }"
        let valid = nowPlaying + upNext + " }" + reorder + target + ".miniPlayerScrollInset()"
        XCTAssertEqual(dropViolations(valid), [])
        for fragment in ["playerManager.audioManager.queue.isEmpty", "settingsManager.activeProfileId", "store.consume(", "playerManager.acceptEpisodeDrop("] {
            XCTAssertFalse(dropViolations(valid.replacingOccurrences(of: fragment, with: "removed")).isEmpty, fragment)
        }
        let onUpNextSection = nowPlaying + upNext + target + " }" + reorder + ".miniPlayerScrollInset()"
        XCTAssertFalse(dropViolations(onUpNextSection).isEmpty)
        let onNowPlayingSection = nowPlaying + target + upNext + " }" + reorder + ".miniPlayerScrollInset()"
        XCTAssertFalse(dropViolations(onNowPlayingSection).isEmpty)
        let beforeReorder = nowPlaying + upNext + " }.listStyle(.plain)" + target + reorder.replacingOccurrences(of: ".listStyle(.plain)", with: "") + ".miniPlayerScrollInset()"
        XCTAssertFalse(dropViolations(beforeReorder).isEmpty)
        XCTAssertFalse(dropViolations(valid.replacingOccurrences(of: "playerManager.acceptEpisodeDrop(sources, before: destinationID)", with: "playerManager.acceptEpisodeDrop(sources, before: destinationID); playerManager.addToQueue(source)")).isEmpty)
    }
    func test_rootControlsCatchUnsharedStoreAndMissingProfileInvalidation() {
        let app = #"""
        @State private var episodeDragStore = EpisodeDragStore()
        WindowGroup { ContentView().environment(\.episodeDragStore, episodeDragStore) }
        Settings { MacSettingsWindow().environment(\.episodeDragStore, episodeDragStore) }
        """#
        let content = #"""
        .onChange(of: settingsManager.activeProfileId) { episodeDragStore?.invalidate() }
        .sheet(item: $nav.modalDestination) { Root().environment(\.episodeDragStore, episodeDragStore) }
        .fullScreenCover(isPresented: $showOnboarding) { Root().environment(\.episodeDragStore, episodeDragStore) }
        .sheet(isPresented: $showOnboarding) { Root().environment(\.episodeDragStore, episodeDragStore) }
        .sheet(item: $nav.deepLinkEpisode) { Root().environment(\.episodeDragStore, episodeDragStore) }
        """#
        XCTAssertEqual(rootViolations(app: app, content: content), [])
        XCTAssertFalse(rootViolations(app: app.replacingOccurrences(of: "episodeDragStore = EpisodeDragStore()", with: "episodeDragStore: EpisodeDragStore? = nil"), content: content).isEmpty)
        XCTAssertFalse(rootViolations(app: app + "EpisodeDragStore()", content: content).isEmpty)
        XCTAssertFalse(rootViolations(app: app.replacingOccurrences(of: ".environment(\\.episodeDragStore, episodeDragStore)", with: ""), content: content).isEmpty)
        XCTAssertFalse(rootViolations(app: app, content: content.replacingOccurrences(of: "episodeDragStore?.invalidate()", with: "")).isEmpty)
        XCTAssertFalse(rootViolations(app: app, content: content.replacingOccurrences(of: ".environment(\\.episodeDragStore, episodeDragStore)", with: "")).isEmpty)
    }
    func test_rootControlsCatchEachIndividualModalInjectionAndIgnoreBait() throws {
        let app = try load("YourPodsApp.swift")
        let content = try load("Views/ContentView.swift")
        XCTAssertEqual(rootViolations(app: app, content: content), [])
        let injection = ".environment(\\.episodeDragStore, episodeDragStore)"
        let anchors = [".sheet(item: $nav.modalDestination)",
                       ".fullScreenCover(isPresented: $showOnboarding)",
                       ".sheet(isPresented: $showOnboarding)",
                       ".sheet(item: $nav.deepLinkEpisode)"]
        for anchor in anchors {
            let range = try XCTUnwrap(content.range(of: anchor))
            let injectionRange = try XCTUnwrap(content.range(of: injection, range: range.lowerBound..<content.endIndex))
            let missing = content.replacingCharacters(in: injectionRange, with: "")
            XCTAssertFalse(rootViolations(app: app, content: missing).isEmpty, anchor)
            let bait = missing + "\n// " + injection + "\nlet bait = " + String(reflecting: injection)
            XCTAssertFalse(rootViolations(app: app, content: bait).isEmpty, "comment/string bait: \(anchor)")
        }
    }

    func test_wrapperControlsCatchEachMissingGuardAndIgnoreBait() {
        let valid = #"""
        struct EpisodeDragSourceModifier {
            func body() {
                if #available(iOS 27, macOS 27, *) {
                    content.draggable(EpisodeDragPayload.self) {
                        guard let store, let settings, let player, let podcasts, let source = source() else { return nil }
                        guard let eligible = EpisodeDragPreparation.eligible(source, currentID: player.audioManager.currentItem?.id, subscriptions: podcasts.subscriptions, isFavorite: {}, favoriteSnapshot: {}) else { return nil }
                        return store.register(eligible, profileID: settings.activeProfileId)
                    }
                } else { content }
            }
        }
        struct EpisodeDropTargetModifier {
            func body() {
                if #available(iOS 27, macOS 27, *) {
                    content.dropDestination(for: EpisodeDragToken.self) { tokens, session in
                        guard session.localSession != nil else { return }
                        if let destination = session.reorderDestination(for: QueueItem.self) {
                            switch destination.position {
                            case .before(let id): receive(tokens, .before(id))
                            case .end: receive(tokens, .end)
                            }
                        } else {
                            guard queueIsEmpty() else { return }
                            receive(tokens, .end)
                        }
                    }
                } else { content }
            }
        }
        """#
        XCTAssertEqual(wrapperViolations(valid), [])
        for fragment in ["#available(iOS 27, macOS 27, *)", "guard let store", "settings.activeProfileId", "player.audioManager.currentItem?.id", "session.localSession != nil", "session.reorderDestination(for: QueueItem.self)", "guard queueIsEmpty()", "case .before(let id)", "case .end:"] {
            XCTAssertFalse(wrapperViolations(valid.replacingOccurrences(of: fragment, with: "removed")).isEmpty, fragment)
        }
        let bait = "// " + valid.replacingOccurrences(of: "\n", with: "\n// ")
        XCTAssertFalse(wrapperViolations(bait).isEmpty)
    }
    func test_sourceControlsCatchRemovalOfEachActualRowAttachment() {
        var files: [String: String] = [:]
        for (file, anchor, fragment) in attachments {
            let body = file.contains("PodcastSearch") ? ".adaptiveEpisodeDragSource { episode.makeQueueItem(audioUrl: audioUrl, podcast: result) }" : fragment
            files[file] = "\(anchor) { Row()\(body) }"
        }
        XCTAssertEqual(attachmentViolations(files), [])
        for (file, _, _) in attachments {
            var missing = files
            missing[file] = missing[file]?.replacingOccurrences(of: ".adaptiveEpisodeDragSource", with: ".removedSource")
            XCTAssertTrue(attachmentViolations(missing).contains { $0.contains(file) }, file)
        }
    }
}

@MainActor
final class EpisodeDragPreparationTests: XCTestCase {
    private func eligible(_ source: EpisodeDragSource, current: String? = nil,
                          subscriptions: [Podcast] = [], starred: Bool = true,
                          snapshot: FavoriteEpisodeSnapshot? = nil) -> EpisodeDragSource? {
        EpisodeDragPreparation.eligible(source, currentID: current, subscriptions: subscriptions,
            isFavorite: { _ in starred }, favoriteSnapshot: { _ in snapshot })
    }

    // Replacing retained source identity with a GUID/transient model loses deletion safety.
    func test_episodeKeepsActualInstanceAndRejectsLiveIneligibility() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let podcast = Podcast(url: "https://example.com/feed", title: "Show")
        context.insert(podcast)
        let episode = Episode(guid: "episode", title: "Episode", audioUrl: "https://example.com/audio", podcast: podcast)
        context.insert(episode)
        guard case .episode(let retained)? = eligible(.episode(episode), subscriptions: [podcast])
        else { return XCTFail("A live subscribed whole episode must be draggable") }
        XCTAssertTrue(retained === episode)
        XCTAssertNil(eligible(.episode(episode), current: "episode", subscriptions: [podcast]))
        XCTAssertNil(eligible(.episode(episode), subscriptions: []))
        episode.audioUrl = nil
        XCTAssertNil(eligible(.episode(episode), subscriptions: [podcast]))
        episode.audioUrl = "https://example.com/audio"
        context.delete(episode)
        XCTAssertNil(eligible(.episode(episode), subscriptions: [podcast]))
        let detached = Episode(guid: "detached", title: "Detached", audioUrl: "https://example.com/audio")
        XCTAssertNil(eligible(.episode(detached), subscriptions: [podcast]))
    }

    // Clearing bounds would silently turn a segment into a whole-episode drag.
    func test_previewPreservesCanonicalItemAndRejectsEitherBoundAndMissingIdentity() {
        let whole = QueueItem(id: "canonical-guid", title: "Episode", podcastTitle: "Show",
            audioUrl: "https://example.com/audio", artworkUrl: nil, durationSeconds: 90,
            podcastUrl: "https://example.com/feed", pubDate: nil)
        guard case .preview(let retained)? = eligible(.preview(whole))
        else { return XCTFail("A complete remote preview must be draggable") }
        XCTAssertEqual(retained, whole)
        XCTAssertNil(eligible(.preview(whole), current: whole.id))
        for variant in 0..<5 {
            var invalid = QueueItem(id: variant == 2 ? "" : "canonical-guid", title: "Episode", podcastTitle: "Show",
                audioUrl: variant == 3 ? "" : "https://example.com/audio", artworkUrl: nil,
                durationSeconds: 90, podcastUrl: variant == 4 ? "" : "https://example.com/feed", pubDate: nil)
            if variant == 0 { invalid.startSec = 0 }
            if variant == 1 { invalid.endSec = 30 }
            XCTAssertNil(eligible(.preview(invalid)), "variant \(variant)")
        }
    }

    // A remembered star remains a GUID so completion can read membership/metadata again.
    func test_favoriteRequiresLiveStarAndSufficientRememberedMetadata() {
        let snapshot = FavoriteEpisodeSnapshot(podcastUrl: "https://example.com/feed", episodeUrl: "https://example.com/audio")
        guard case .favorite(let guid)? = eligible(.favorite(guid: "favorite"), snapshot: snapshot)
        else { return XCTFail("A queueable stored favorite must be draggable") }
        XCTAssertEqual(guid, "favorite")
        XCTAssertNil(eligible(.favorite(guid: "favorite"), current: "favorite", snapshot: snapshot))
        XCTAssertNil(eligible(.favorite(guid: "favorite"), starred: false, snapshot: snapshot))
        XCTAssertNil(eligible(.favorite(guid: "favorite")))
        XCTAssertNil(eligible(.favorite(guid: ""), snapshot: snapshot))
        XCTAssertNil(eligible(.favorite(guid: "favorite"), snapshot: FavoriteEpisodeSnapshot(episodeUrl: "https://example.com/audio")))
        XCTAssertNil(eligible(.favorite(guid: "favorite"), snapshot: FavoriteEpisodeSnapshot(podcastUrl: "https://example.com/feed")))
    }

    func test_missingStoreInjectionIsOptional() {
        XCTAssertNil(EnvironmentValues().episodeDragStore)
    }
}
