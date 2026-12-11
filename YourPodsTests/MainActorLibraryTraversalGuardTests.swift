import XCTest

/// Guards the crash class behind the 26.9.0 scene-create watchdog kill
/// (0x8BADF00D): a main-actor SwiftData traversal of the WHOLE library sitting on the
/// playback progress-push path.
///
/// `EpisodeActionSyncService.buildEpisodeIndex()` walks `subscriptions × podcast.episodes`.
/// Every `podcast.episodes` access is a SwiftData to-many fault — one fetch per podcast,
/// materializing every `Episode` row in the library. The service is `@MainActor`, and an
/// unstructured `Task {}` inside a `@MainActor` method inherits the actor, so
/// `PlayerManager.syncProgress()`'s push Task ran the entire traversal on the main thread,
/// every `syncInterval`, for the length of a playback session. After 18 hours of
/// background playback the FRONTBOARD scene-create watchdog caught the main thread inside
/// it and killed the app; the crash report's app CPU was 2%, so it was blocked on store
/// I/O, not spinning.
///
/// **The rule:** only the BULK path may build the index — it canonicalizes a whole server
/// window of actions at once, so paying for the index there is what the index is for.
/// Single-action call sites must use the bounded `canonicalActionKey(for:)` lookup, which
/// costs two predicate fetches instead of the whole table.
///
/// A unit test cannot reproduce a 30-second wall-clock watchdog, so — exactly as with
/// `AVAssetSyncAccessGuardTests` and `WidgetInteractivityGuardTests` — a source scan is
/// the only enforcement that actually runs.
final class MainActorLibraryTraversalGuardTests: XCTestCase {

    /// The one function allowed to build the whole-library index.
    ///
    /// `syncEpisodeActions` applies a full window of server actions in one pass, so it
    /// resolves many keys per call and the O(library) index genuinely amortises. Adding a
    /// name here is a deliberate act: it means "this call site resolves enough keys to be
    /// worth faulting the entire episode table on the main actor."
    private static let allowedIndexBuilders: Set<String> = ["syncEpisodeActions"]

    /// This file necessarily embeds `buildEpisodeIndex()` as string literals (the scanned
    /// token, the allowlist prose). Scanning its own source would be a category error.
    private static let excludedFileName = "MainActorLibraryTraversalGuardTests.swift"

    private static let indexBuilder = "buildEpisodeIndex()"

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()               // …/YourPodsTests
        root.deleteLastPathComponent()               // repo root
        return root
    }

    private var serviceFile: URL {
        repoRoot().appendingPathComponent("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift")
    }

    /// Call sites of the index builder in `source`, each paired with the name of the
    /// function that encloses it. The declaration line itself is not a call site.
    private func indexBuildCallSites(in source: String) -> [(function: String, line: Int)] {
        let lines = source.components(separatedBy: "\n")
        var sites: [(function: String, line: Int)] = []

        for (offset, line) in lines.enumerated() {
            guard line.contains(Self.indexBuilder) else { continue }
            guard !line.contains("func \(Self.indexBuilder)") else { continue }   // the declaration
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///"), !trimmed.hasPrefix("*") else { continue }

            var enclosing = "<file scope>"
            for previous in stride(from: offset - 1, through: 0, by: -1) {
                if let name = Self.functionName(declaredOn: lines[previous]) {
                    enclosing = name
                    break
                }
            }
            sites.append((function: enclosing, line: offset + 1))
        }
        return sites
    }

    /// The function name declared on `line`, or nil if `line` is not a function
    /// declaration. Matches `func name(`, with any leading access modifiers.
    private static func functionName(declaredOn line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { return nil }
        guard let range = trimmed.range(of: #"(^|\s)func\s+[A-Za-z_][A-Za-z0-9_]*\s*[(<]"#,
                                        options: .regularExpression) else { return nil }
        let declaration = trimmed[range]
        guard let nameStart = declaration.range(of: "func ") else { return nil }
        let rest = declaration[nameStart.upperBound...]
        let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        return name.isEmpty ? nil : String(name)
    }

    // MARK: - The guard

    func test_onlyTheBulkPathBuildsTheWholeLibraryIndex() throws {
        let source = try String(contentsOf: serviceFile, encoding: .utf8)

        // Sanity: a scan that finds nothing must fail loudly rather than pass vacuously.
        // If `buildEpisodeIndex` is renamed, these are what make the rename visible
        // instead of silently retiring the guard.
        XCTAssertTrue(source.contains("func \(Self.indexBuilder)"),
                      "\(Self.indexBuilder) is not declared in EpisodeActionSyncService.swift — this guard is scanning for a name that no longer exists, so it can no longer fail. Re-point it at the current index builder.")

        let sites = indexBuildCallSites(in: source)
        XCTAssertFalse(sites.isEmpty,
                       "found no call sites of \(Self.indexBuilder) — either the bulk path stopped using it (retire this guard deliberately) or the scanner is broken.")

        let offenders = sites.filter { !Self.allowedIndexBuilders.contains($0.function) }
        XCTAssertTrue(offenders.isEmpty, """
            \(Self.indexBuilder) is called from a path that is not allowed to fault the whole library:
            \(offenders.map { "  EpisodeActionSyncService.swift:\($0.line) in \($0.function)()" }.joined(separator: "\n"))

            It walks subscriptions × podcast.episodes on the @MainActor, which is what blew the
            30s scene-create watchdog budget in 26.9.0. Single-action call sites must use the
            bounded canonicalActionKey(for:) lookup instead. If this call site really does resolve
            a whole window of keys at once, add its function name to allowedIndexBuilders and say
            why here.
            """)
    }

    /// No other file may reach for the index builder either — the rule is about the cost,
    /// not about one file.
    func test_noOtherSourceFileBuildsTheWholeLibraryIndex() throws {
        let root = repoRoot().appendingPathComponent("YourPods/YourPods")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != Self.excludedFileName } ?? []

        XCTAssertGreaterThan(files.count, 50,
                             "found only \(files.count) .swift files under \(root.path) — implausibly low, the scan is misrooted")

        var offenders: [String] = []
        for file in files where file.lastPathComponent != "EpisodeActionSyncService.swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains(Self.indexBuilder) else { continue }
            for site in indexBuildCallSites(in: source) {
                offenders.append("  \(file.lastPathComponent):\(site.line) in \(site.function)()")
            }
        }

        XCTAssertTrue(offenders.isEmpty, """
            \(Self.indexBuilder) escaped EpisodeActionSyncService:
            \(offenders.joined(separator: "\n"))
            Use the bounded canonicalActionKey(for:) lookup.
            """)
    }

    // MARK: - Hot paths that must not walk the library

    /// Functions that fire on a REPEATING path while audio plays, and therefore must never
    /// fault the whole episode table.
    ///
    /// The shape being banned is `for podcast in subscriptions { ... podcast.episodes ... }`.
    /// Each `podcast.episodes` access is a SwiftData to-many fault, so the loop costs one SQL
    /// fetch per podcast and materializes every Episode row. On a `@MainActor` type, on a path
    /// that repeats every few seconds for the length of a listening session, that is precisely
    /// what the scene-create watchdog killed a 26.9.0 build for.
    ///
    /// Entries here are the ones with a confirmed repeating trigger:
    ///
    /// - `enqueueOutboxAction` / `sendActionLocally` — a 5s timer drives
    ///   `PlayerManager.syncProgress()`, which pushes every `syncInterval`. This is the
    ///   original crash site.
    /// - `updateEpisodeProgressByGuid` — `PlayerManager.updateProgress(episodeId:position:)`
    ///   calls it UNCONDITIONALLY ("(1) Always persist") from the WatchConnectivity
    ///   `update_progress` handler, which the watch sends every 10-30s for the whole of a
    ///   Watch playback session. It also writes (`safeSave()`) straight after, so a slow
    ///   traversal here drags a store write along with it.
    /// - `updateEpisodeProgress` — `PlayerManager.updateLocalProgress` calls it every 5 s of playback.
    ///   It once resolved the episode with `subscriptions.first(where:)` and then `podcast.episodes.first(where:)`:
    ///   after each sync `refreshAllFromStore` drops the relationship cache, so the next tick re-faulted every
    ///   Episode of that show on the main actor, and every tick after it scanned them linearly.
    /// - `pruneFinishedFromUpNext` / `finishedUpNextIds` — the gPodder Up Next prune runs
    ///   after the pull `handleItemChanged` fires on every episode change, auto-advance
    ///   included, as well as at the end of every gPodder sync.
    /// - `autoHideUnplayedEpisodes` — the duration sweep runs at the tail of every `refreshAndSync` on every profile
    ///   and again on each foreground. It walked `podcast.episodes` for every subscription, faulting the whole
    ///   library on the main actor each time; it now reads one predicate fetch.
    /// - `episodeForSideChannelKey` — runs per pulled Pro `/playback/recent` row (the server emits `hidden` on every
    ///   row, 500 to a page), on every sync while audio plays, and per episode of a first-subscribe auto-hide sweep.
    ///   It walked `subscriptions × podcast.episodes` up to three times per key.
    /// - `buildLocalEpisodeLookup` — every Pro full queue sync (and the Mac panel refresh) builds it, up to
    ///   three times; it walked every subscription's `episodes` on the main actor.
    ///
    /// This list is deliberately NOT "every function that touches subscriptions" — plenty of
    /// one-shot, user-initiated traversals are perfectly fine. It is the repeating ones.
    private static let hotPathsThatMustNotWalkTheLibrary: [(file: String, function: String)] = [
        ("YourPods/YourPods/State/PodcastManager.swift", "updateEpisodeProgress"),
        ("YourPods/YourPods/State/PodcastManager.swift", "updateEpisodeProgressByGuid"),
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "enqueueOutboxAction"),
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "sendActionLocally"),
        ("YourPods/YourPods/State/PlayerManager.swift", "pruneFinishedFromUpNext"),
        ("YourPods/YourPods/State/PodcastManager.swift", "finishedUpNextIds"),
        ("YourPods/YourPods/State/PodcastManager.swift", "autoHideUnplayedEpisodes"),
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "episodeForSideChannelKey"),
        // Runs after every SyncStore apply while audio plays (the map holds the playing episode's own progress).
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "applySkippedActionOnMain"),
        ("YourPods/YourPods/State/PlayerManager.swift", "buildLocalEpisodeLookup"),
    ]

    /// The body of the first `func <name>(` in `source`, by brace balance.
    /// Returns nil when the function is not found, so a rename fails the test loudly.
    static func functionBody(named name: String, in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            $0.range(of: "(^|\\s)func\\s+" + name + "\\s*[(<]", options: .regularExpression) != nil
        }) else { return nil }

        var depth = 0
        var seenOpen = false
        var body: [String] = []
        for line in lines[start...] {
            for character in line {
                if character == "{" { depth += 1; seenOpen = true }
                if character == "}" { depth -= 1 }
            }
            body.append(line)
            if seenOpen && depth <= 0 { break }
        }
        return body.joined(separator: "\n")
    }

    /// The played-state writers found the episode through `podcast.episodes`, which faults the show's whole
    /// list and can be stale after a background insert (the write then silently does nothing).
    func test_playedStateWritersResolveTheEpisodeWithABoundedFetch() throws {
        let url = repoRoot().appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        for name in ["markEpisodeAsInteracted", "markEpisodePlayedLocally",
                     "markEpisodeAsUnplayedLocally", "markEpisodeAsUnplayed"] {
            let body = try XCTUnwrap(Self.functionBody(named: name, in: source),
                                     "\(name) not found — this guard can no longer fail; re-point it")
            XCTAssertFalse(body.contains(".episodes"), """
                \(name) faults the show's whole episode list on the main actor, and the relationship can be stale \
                after a background insert. Use episode(guid:ofSubscribedPodcast:).
                """)
        }
    }

    /// The back-fill runs every sync, in every orchestrator, for every opted-in show.
    func test_backfillCandidatesAreFetched_notWalkedFromTheRelationship() throws {
        let url = repoRoot().appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let body = try XCTUnwrap(Self.functionBody(named: "freshUnplayedCandidates", in: source),
                                 "freshUnplayedCandidates not found — re-point this guard")
        XCTAssertFalse(body.contains(".episodes"), """
            The auto-queue/auto-download back-fill runs every sync for every opted-in show; walking podcast.episodes \
            faults the show's whole list on the main actor right after the reconcile dropped the cache.
            """)
    }

    /// Each undo entry names its guids, so neither undo needs every subscribed show's episodes.
    func test_undoPathsResolveTheirGuidsWithOneFetch() throws {
        let url = repoRoot().appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        for name in ["undoBulkAction", "undoAutoHide"] {
            let body = try XCTUnwrap(Self.functionBody(named: name, in: source), "\(name) not found — re-point this guard")
            XCTAssertFalse(body.contains("$0.episodes"),
                           "\(name) flattens every subscribed show's episodes on the main actor; fetch the entry's guids")
        }
    }

    func test_repeatingPathsDoNotFaultTheWholeLibrary() throws {
        var offenders: [String] = []

        for entry in Self.hotPathsThatMustNotWalkTheLibrary {
            let url = repoRoot().appendingPathComponent(entry.file)
            let source = try String(contentsOf: url, encoding: .utf8)

            guard let body = Self.functionBody(named: entry.function, in: source) else {
                XCTFail("\(entry.function) not found in \(entry.file) — this guard is pinned to a name that no longer exists, so it can no longer fail. Re-point it.")
                continue
            }

            // The banned shape needs BOTH halves: reaching a podcast through the subscription list
            // (a loop over it, or `subscriptions.first(where:)`), and faulting that podcast's episodes.
            let reachesPodcastsThroughSubscriptions = body.contains("in subscriptions") || body.contains("subscriptions.first")
                || body.contains("in podcastManager.subscriptions")
            if reachesPodcastsThroughSubscriptions && body.contains(".episodes") {
                offenders.append("  \(entry.file) — \(entry.function)()")
            }
        }

        XCTAssertTrue(offenders.isEmpty, """
            These repeat-while-playing functions walk the whole library on the @MainActor:
            \(offenders.joined(separator: "\n"))

            `for podcast in subscriptions { ... podcast.episodes ... }` faults every Episode row.
            On a path that fires every few seconds for a whole listening session, that is the
            26.9.0 scene-create watchdog kill. Use a bounded predicate fetch scoped back
            through `subscriptions` instead.
            """)
    }

    // MARK: - Repeating paths that must not fetch per item

    /// A second shape of the same crash class, and one a source scan is needed for because
    /// it does not look like a traversal: `queue.filter { isEpisodePlayed(guid:) }`.
    ///
    /// `PodcastManager.isEpisodePlayed(guid:)` runs an unindexed `FetchDescriptor<Episode>`
    /// — `Episode.guid` carries no index, so every call is a full table scan. An N-item
    /// queue therefore cost N scans on the `@MainActor`, and
    /// `PlayerManager.clearPlayedEpisodesFromQueue` is called unconditionally from
    /// `ProSyncOrchestrator.syncPlaybackChain` on every foreground sync
    /// (`scenePhase == .active`) as well as every `BGAppRefreshTask` — main-thread blocking
    /// right inside the scene-create watchdog window that killed a 26.9.0 build. The batched
    /// `PodcastManager.playedStatus(forGuids:)` is one scan with the same semantics.
    ///
    /// The rule is deliberately narrow: a single bounded `isEpisodePlayed` call (the
    /// current item) is fine and still lives in this function. What is banned is the call
    /// appearing INSIDE a per-element closure.
    private static let perItemFetchesInLoops: [(file: String, function: String, fetch: String, batched: String)] = [
        ("YourPods/YourPods/State/PlayerManager.swift",
         "clearPlayedEpisodesFromQueue",
         "isEpisodePlayed",
         "playedStatus(forGuids:"),
        // The side-channel applies resolve a whole pulled window's keys at once. `functionBody` takes the
        // first `applyCompletedChanges`, the `pulledAt:` overload, so that path is pinned by the hot-path entry only.
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "applyHiddenChanges",
         "episodeForSideChannelKey", "episodesForSideChannelKeys("),
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "applyUncompletedChanges",
         "episodeForSideChannelKey", "episodesForSideChannelKeys("),
        // A bulk "Mark as Played" resolves its batch's keys in one fetch. Bare name: `fetch` goes into a regex.
        ("YourPods/YourPods/Services/Sync/EpisodeActionSyncService.swift", "enqueueOutboxActions",
         "canonicalActionKey", "subscribedEpisodes(forGuids:"),
    ]

    /// `source` with comment-only lines dropped and all whitespace squeezed out, so the
    /// scan sees code shape rather than formatting: the banned one-liner and the same
    /// revert spread over three lines collapse to the same string. Comments must go first
    /// — the fixed function's own comments necessarily NAME the banned call, and a scanner
    /// that matched prose would fail on its own fix.
    static func squeezedCode(of body: String) -> String {
        body
            .components(separatedBy: "\n")
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("//") && !trimmed.hasPrefix("///") && !trimmed.hasPrefix("*")
            }
            .joined(separator: "\n")
            .filter { !$0.isWhitespace }
    }

    func test_repeatingPathsDoNotFetchOncePerQueueItem() throws {
        var offenders: [String] = []

        for entry in Self.perItemFetchesInLoops {
            let url = repoRoot().appendingPathComponent(entry.file)
            let source = try String(contentsOf: url, encoding: .utf8)

            guard let body = Self.functionBody(named: entry.function, in: source) else {
                XCTFail("\(entry.function) not found in \(entry.file) — this guard is pinned to a name that no longer exists, so it can no longer fail. Re-point it.")
                continue
            }
            let code = Self.squeezedCode(of: body)

            // The banned shape: a filter closure whose body reaches the per-item fetch.
            // `[^}]*` keeps the match inside the closure, so the single bounded call that
            // legitimately remains elsewhere in the function is not a hit.
            if code.range(of: "filter\\{[^}]*" + entry.fetch, options: .regularExpression) != nil {
                offenders.append("  \(entry.file) — \(entry.function)() calls \(entry.fetch) inside a filter closure")
            }

            // Positive half: the batched call must still be there. Without this, deleting
            // it and hand-rolling the loop some other way passes the ban above by finding
            // nothing.
            XCTAssertTrue(code.contains(Self.squeezedCode(of: entry.batched)),
                          "\(entry.function)() no longer calls \(entry.batched) — either it found another batched route (re-point this guard) or the per-item fetch is back in a shape this scan does not match.")
        }

        XCTAssertTrue(offenders.isEmpty, """
            These sync-cadence functions run one unindexed store fetch PER queue item:
            \(offenders.joined(separator: "\n"))

            PodcastManager.isEpisodePlayed(guid:) is a full table scan (Episode.guid is not
            indexed), so an N-item queue costs N scans on the @MainActor, on every foreground
            sync and every BGAppRefreshTask, inside the scene-create watchdog window that
            killed a 26.9.0 build. Use the batched PodcastManager.playedStatus(forGuids:)
            instead: one scan, identical semantics — including that a guid with no row is
            ABSENT from the map, which the caller must read as "leave it queued".
            """)
    }

    /// The batched helper must actually BE batched.
    ///
    /// Nothing else in the suite can see this. `playedStatus(forGuids:)` reimplemented as
    /// `guids.map { isEpisodePlayed(guid: $0) }` returns byte-identical values, passes
    /// every behavioural test written for it, and passes the call-site rule above — while
    /// quietly restoring the N-scans-per-sync cost the whole change exists to remove. The
    /// cost claim would then rest on nothing at all.
    ///
    /// **What this pins, precisely:** that the happy path builds ONE set-membership
    /// predicate. It does NOT pin the absence of other fetches, and cannot — the `catch`
    /// fallback is deliberately a per-guid loop, so "no per-guid fetch anywhere in this
    /// function" is not a property the fixed code has. Narrow on purpose: a guard whose
    /// stated property its assertion cannot measure is not evidence.
    func test_batchedPlayedStatusUsesASetMembershipPredicate() throws {
        let url = repoRoot().appendingPathComponent("YourPods/YourPods/State/PodcastManager.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        guard let body = Self.functionBody(named: "playedStatus", in: source) else {
            return XCTFail("playedStatus(forGuids:) not found in PodcastManager.swift — this guard is pinned to a name that no longer exists, so it can no longer fail. Re-point it.")
        }

        XCTAssertTrue(Self.squeezedCode(of: body).contains("guidSet.contains($0.guid)"), """
            playedStatus(forGuids:) no longer builds a set-membership predicate.

            One fetch for the whole guid list is the entire point: PlayerManager calls this
            once per sync cycle with the whole Up Next queue, on the @MainActor, and
            Episode.guid is unindexed, so every fetch is a full table scan. A per-guid
            implementation returns exactly the same values and passes every other test in
            this suite while restoring the main-thread cost that killed a 26.9.0 build.
            """)
    }

    /// The real scan is only as good as its parser. Fixtures, not the live file, so a
    /// scanner that silently stopped matching fails here instead of passing by finding
    /// nothing.
    func test_scannerCatchesThePerItemFetchInBothFormattings() {
        let oneLiner = """
        func clearPlayedEpisodesFromQueue(podcastManager: PodcastManager) {
            let filtered = audioManager.queue.filter { !podcastManager.isEpisodePlayed(guid: $0.id) }
        }
        """
        let multiLine = """
        func clearPlayedEpisodesFromQueue(podcastManager: PodcastManager) {
            let filtered = audioManager.queue.filter {
                !podcastManager.isEpisodePlayed(guid: $0.id)
            }
        }
        """
        let fixed = """
        func clearPlayedEpisodesFromQueue(podcastManager: PodcastManager) {
            // the old shape was queue.filter { isEpisodePlayed(guid:) } — prose, not code
            if let current = audioManager.currentItem, podcastManager.isEpisodePlayed(guid: current.id) {
                markCurrentEpisodeAsPlayed(fromSync: true)
            }
            let playedByGuid = podcastManager.playedStatus(forGuids: audioManager.queue.map(\\.id))
            let filtered = audioManager.queue.filter { playedByGuid[$0.id] != true }
        }
        """
        let pattern = "filter\\{[^}]*isEpisodePlayed"

        for (label, fixture) in [("one-liner", oneLiner), ("multi-line", multiLine)] {
            guard let body = MainActorLibraryTraversalGuardTests.functionBody(
                named: "clearPlayedEpisodesFromQueue", in: fixture) else {
                XCTFail("\(label): body extraction failed")
                continue
            }
            XCTAssertNotNil(Self.squeezedCode(of: body).range(of: pattern, options: .regularExpression),
                            "\(label): the scan must catch the per-item fetch regardless of line breaks")
        }

        guard let fixedBody = MainActorLibraryTraversalGuardTests.functionBody(
            named: "clearPlayedEpisodesFromQueue", in: fixed) else {
            return XCTFail("fixed fixture: body extraction failed")
        }
        let fixedCode = Self.squeezedCode(of: fixedBody)
        XCTAssertNil(fixedCode.range(of: pattern, options: .regularExpression),
                     "the fixed shape must be green — a single bounded isEpisodePlayed call outside any closure is fine, and a comment naming the banned call must not trip the scan")
        XCTAssertTrue(fixedCode.contains(Self.squeezedCode(of: "playedStatus(forGuids:")),
                      "the positive half must find the batched call in the fixed shape")
    }

    // MARK: - The app-open path

    /// Brace-balanced body of the first block whose opening line contains `marker`.
    /// Same limitation as `functionBody(named:in:)` — braces inside string literals would
    /// confuse it, and the blocks this scans have none.
    static func blockBody(openedByLineContaining marker: String, in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains(marker) }) else { return nil }

        var depth = 0
        var seenOpen = false
        var body: [String] = []
        for line in lines[start...] {
            for character in line {
                if character == "{" { depth += 1; seenOpen = true }
                if character == "}" { depth -= 1 }
            }
            body.append(line)
            if seenOpen && depth <= 0 { break }
        }
        return body.joined(separator: "\n")
    }

    /// Blocks that run while the app is opening and must not walk the library.
    ///
    /// A cold launch from a `yourpods://episode?…` link (a shared link, or any
    /// Shortcuts/Spotlight `EpisodeEntity` tap), or a Control Center media-suggestion tap,
    /// delivers its payload inside the FRONTBOARD scene-create window — alongside
    /// `performStartupSave()`, an ~11-second per-podcast write pass on the same SQLite
    /// store. A to-many relationship walk here faults every `Episode` row of every
    /// subscribed podcast it visits, which is the 26.9.0 watchdog kill (0x8BADF00D) in the one
    /// window where the watchdog is already counting.
    ///
    /// All three resolve a guid, and all three must do it through
    /// `PodcastManager.subscribedEpisode(guid:)` / `isEpisodeKnown(guid:)`. That is not
    /// only about cost: `.onOpenURL` decides the sheet should open and the `deepLinkEpisode`
    /// sheet re-resolves the same guid to display it. While those were two different
    /// expressions they could disagree, and the user landed on "This episode isn't
    /// available." for an episode the router had just called known. One function each.
    ///
    /// `sanity` is a token that must appear in the extracted body — without it, a scanner
    /// that drifted onto the wrong block would pass by finding nothing.
    private static let appOpenBlocksThatMustNotWalkTheLibrary:
        [(file: String, marker: String, sanity: String)] = [
        // The router's closures live in `DeepLinkRouter.live(podcastManager:)` (so "About this podcast" opens a page through the same
        // ones): the app's block builds it, and the factory's own body is held to the same rule.
        ("YourPods/YourPods/YourPodsApp.swift", ".onOpenURL {", "DeepLinkRouter.live("),
        ("YourPods/YourPods/Services/DeepLinkRouter.swift", "static func live(podcastManager:", "isEpisodeKnown(guid:"),
        ("YourPods/YourPods/YourPodsApp.swift", ".onContinueUserActivity(\"INPlayMediaIntent\")", "playEpisode"),
        ("YourPods/YourPods/Views/ContentView.swift", ".sheet(item: $nav.deepLinkEpisode)", "EpisodeDetailSheet("),
    ]

    func test_appOpenPathsDoNotFaultTheWholeLibrary() throws {
        for entry in Self.appOpenBlocksThatMustNotWalkTheLibrary {
            let file = repoRoot().appendingPathComponent(entry.file)
            let source = try String(contentsOf: file, encoding: .utf8)

            guard let body = Self.blockBody(openedByLineContaining: entry.marker, in: source) else {
                XCTFail("no `\(entry.marker)` block in \(entry.file) — this guard is pinned to a shape that no longer exists, so it can no longer fail. Re-point it.")
                continue
            }

            XCTAssertTrue(body.contains(entry.sanity),
                          "the extracted `\(entry.marker)` body in \(entry.file) does not contain `\(entry.sanity)` — the scanner is looking at the wrong block")

            // Comments are stripped first: these blocks necessarily EXPLAIN the shape they
            // no longer use, and a scanner that matched prose would fail on its own fix —
            // the same reason `indexBuildCallSites` skips `//` lines.
            XCTAssertFalse(Self.squeezedCode(of: body).contains(".episodes"), """
                \(entry.file) — the `\(entry.marker)` block walks `.episodes`:

                \(body)

                Every access to a podcast's to-many episodes relationship is a SwiftData fault.
                This block runs while the app is opening — a cold launch resolves it inside the
                scene-create window, next to performStartupSave() on the same store — so a
                library walk here is the 26.9.0 watchdog kill (0x8BADF00D). Ask
                PodcastManager instead: `subscribedEpisode(guid:)` is a bounded predicate fetch
                scoped back through `subscriptions`, and `isEpisodeKnown(guid:)` wraps it.
                """)
        }
    }

    /// The deep-link decision and the sheet that acts on it must resolve through the same
    /// function, so they cannot disagree about whether an episode exists.
    ///
    /// This is the regression that would not look like one: `.onOpenURL` answering "known"
    /// from a predicate fetch while `ContentView` re-resolved with its own walk meant a
    /// stale forward relationship could make the router say yes and the sheet find nothing
    /// — dropping the user on "This episode isn't available." for an episode they had.
    /// Nothing behavioural catches that; the two expressions have to be one call.
    func test_deepLinkDecisionAndSheetResolveThroughTheSameLookup() throws {
        let app = try String(contentsOf: repoRoot().appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let content = try String(contentsOf: repoRoot().appendingPathComponent("YourPods/YourPods/Views/ContentView.swift"), encoding: .utf8)

        let routerSource = try String(contentsOf: repoRoot().appendingPathComponent("YourPods/YourPods/Services/DeepLinkRouter.swift"), encoding: .utf8)
        guard let open = Self.blockBody(openedByLineContaining: ".onOpenURL {", in: app),
              let router = Self.blockBody(openedByLineContaining: "static func live(podcastManager:", in: routerSource),
              let sheet = Self.blockBody(openedByLineContaining: ".sheet(item: $nav.deepLinkEpisode)", in: content) else {
            return XCTFail("one of the deep-link blocks no longer exists — re-point this guard.")
        }
        XCTAssertTrue(Self.squeezedCode(of: open).contains("DeepLinkRouter.live(podcastManager:podcastManager)"),
                      ".onOpenURL no longer builds its router through DeepLinkRouter.live(podcastManager:) — a second copy of the closures could disagree with the sheet.")

        XCTAssertTrue(Self.squeezedCode(of: router).contains("isEpisodeKnown(guid:"),
                      ".onOpenURL no longer asks PodcastManager.isEpisodeKnown(guid:) — if it resolves the guid some other way, it can disagree with the sheet that consumes its answer.")
        XCTAssertTrue(Self.squeezedCode(of: sheet).contains("subscribedEpisode(guid:"),
                      "the deepLinkEpisode sheet no longer resolves through PodcastManager.subscribedEpisode(guid:) — it must use the same lookup isEpisodeKnown wraps, or a link the router accepted can land on the \"isn't available\" dead end.")
    }

    func test_scannerExtractsABlockBodyByBraceBalance() {
        let fixture = """
        .before { _ = subscriptions.map { $0.episodes } }
        .onOpenURL { url in
            let router = Router(
                isKnown: { guid in lookup(guid) })
            apply(router)
        }
        .after { _ = subscriptions.map { $0.episodes } }
        """
        guard let body = Self.blockBody(openedByLineContaining: ".onOpenURL {", in: fixture) else {
            return XCTFail("fixture extraction failed")
        }
        XCTAssertTrue(body.contains("let router = Router("))
        XCTAssertFalse(body.contains(".episodes"),
                       "extraction must stop at the block's closing brace, not run into its neighbours")
        XCTAssertNil(Self.blockBody(openedByLineContaining: ".noSuchModifier {", in: fixture))
    }

    /// The comment-stripping is load-bearing, not cosmetic: the fixed blocks describe the
    /// shape they replaced, so a scanner that read prose would go red on its own fix.
    func test_scannerIgnoresTheBannedShapeInsideComments() {
        let fixture = """
        .onOpenURL { url in
            // never `subscriptions.contains { $0.episodes.contains { … } }` — that faults
            /// every row. Ask PodcastManager instead.
            isEpisodeKnown: { guid in podcastManager.isEpisodeKnown(guid: guid) }
        }
        """
        guard let body = Self.blockBody(openedByLineContaining: ".onOpenURL {", in: fixture) else {
            return XCTFail("fixture extraction failed")
        }
        XCTAssertTrue(body.contains(".episodes"), "precondition: the fixture's COMMENT names the banned token")
        XCTAssertFalse(Self.squeezedCode(of: body).contains(".episodes"),
                       "a comment naming the banned shape must not trip the scan")
    }

    func test_scannerFindsFunctionBodiesByBraceBalance() {
        let fixture = """
        func before() {
            for podcast in subscriptions { _ = podcast.episodes }
        }

        func target(guid: String) -> Episode? {
            let x = fetch(guid)
            if x == nil { return nil }
            return x
        }

        func after() {
            for podcast in subscriptions { _ = podcast.episodes }
        }
        """
        let body = Self.functionBody(named: "target", in: fixture)
        XCTAssertNotNil(body)
        XCTAssertTrue(body!.contains("let x = fetch(guid)"))
        XCTAssertFalse(body!.contains("in subscriptions"),
                       "body extraction must stop at the function's closing brace, not run into its neighbours")
        XCTAssertNil(Self.functionBody(named: "noSuchFunction", in: fixture))
    }

    /// Recently Updated for the watch and CarPlay, and CarPlay's per-show episode count, faulted every
    /// Episode of every show on the main actor, on every hide batch, recents request and CarPlay recheck.
    private static let watchAndCarPlaySurfaces: [(file: String, function: String)] = [
        ("YourPods/YourPods/Services/WatchService.swift", "sendRecentEpisodes"),
        ("YourPods/YourPods/Services/CarPlayService.swift", "recentEpisodes"),
        ("YourPods/YourPods/Services/CarPlayService.swift", "buildPodcastListItem"),
    ]

    func test_watchAndCarPlaySurfacesDoNotFaultTheWholeLibrary() throws {
        var offenders: [String] = []
        for entry in Self.watchAndCarPlaySurfaces {
            let source = try String(contentsOf: repoRoot().appendingPathComponent(entry.file), encoding: .utf8)
            guard let body = Self.functionBody(named: entry.function, in: source) else {
                XCTFail("\(entry.function) not found in \(entry.file) — re-point this guard"); continue
            }
            let code = Self.squeezedCode(of: body)
            if code.contains("flatMap{$0.episodes}") || code.contains(".episodes.count") {
                offenders.append("  \(entry.file) — \(entry.function)()")
            }
        }
        XCTAssertTrue(offenders.isEmpty, "these watch/CarPlay builders fault every Episode on the main actor:\n\(offenders.joined(separator: "\n"))")
    }

    /// The Podcasts tab rebuilds on every episode entering the player; it reads the per-show counts
    /// with one call per build, not one store query inside each row builder.
    func test_carPlayPodcastsTabReadsEpisodeCountsOncePerBuild() throws {
        let source = try String(contentsOf: repoRoot().appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift"),
                                encoding: .utf8)
        let row = Self.squeezedCode(of: try XCTUnwrap(Self.functionBody(named: "buildPodcastListItem", in: source),
                                                      "buildPodcastListItem moved — re-point this guard"))
        let tab = Self.squeezedCode(of: try XCTUnwrap(Self.functionBody(named: "buildPodcastsTab", in: source),
                                                      "buildPodcastsTab moved — re-point this guard"))
        XCTAssertFalse(row.contains("podcastManager?.episodeCount"), "a row builder must not query the store once per show")
        XCTAssertEqual(tab.components(separatedBy: "episodeCountsBySubscribedPodcast()").count - 1, 1,
                       "the Podcasts tab reads every show's count with one call per build")
    }

    // MARK: - Scanner self-checks
    //
    // The real scan above is only as good as the parser. These pin the parser against
    // fixtures rather than against the live file, so a scanner that silently stopped
    // matching would fail here instead of passing the real scan by finding nothing.

    /// The badge runs after every sync and on every foreground, so it counts with the store instead of faulting every
    /// show's episodes on the main actor. The `hotPathsThatMustNotWalkTheLibrary` guard cannot see this body: it
    /// matches `in subscriptions`, and this one said `in podcastManager.subscriptions`.
    func test_badgeCount_doesNotWalkTheLibrary() throws {
        let file = repoRoot().appendingPathComponent("YourPods/YourPods/Services/BadgeService.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let body = try XCTUnwrap(Self.functionBody(named: "calculateUnplayedCount", in: source),
                                 "calculateUnplayedCount moved — re-point this guard")
        XCTAssertFalse(Self.squeezedCode(of: body).contains(".episodes"),
                       "the badge runs after every sync and every foreground: count with the store, never fault every Episode")
    }

    func test_scannerAttributesCallSiteToItsEnclosingFunction() {
        let fixture = """
        func allowedBulkPath() {
            let index = buildEpisodeIndex()
        }

        private func hotSingleActionPath() -> String {
            let index = buildEpisodeIndex()
            return "x"
        }
        """
        let sites = indexBuildCallSites(in: fixture)
        XCTAssertEqual(sites.map(\.function), ["allowedBulkPath", "hotSingleActionPath"])
        XCTAssertEqual(sites.map(\.line), [2, 6])
    }

    func test_scannerIgnoresTheDeclarationAndComments() {
        let fixture = """
        // buildEpisodeIndex() in a comment is not a call site
        func buildEpisodeIndex() -> EpisodeIndex {
            /// buildEpisodeIndex() in a doc comment is not one either
            return EpisodeIndex()
        }
        """
        XCTAssertTrue(indexBuildCallSites(in: fixture).isEmpty)
    }

    func test_scannerReadsFunctionNamesWithModifiersAndGenerics() {
        XCTAssertEqual(Self.functionName(declaredOn: "    private func hotPath() {"), "hotPath")
        XCTAssertEqual(Self.functionName(declaredOn: "@discardableResult func enqueue(_ a: A) -> String {"), "enqueue")
        XCTAssertEqual(Self.functionName(declaredOn: "    func apply<T>(_ v: T) {"), "apply")
        XCTAssertNil(Self.functionName(declaredOn: "    let index = buildEpisodeIndex()"))
        XCTAssertNil(Self.functionName(declaredOn: "    /// func notADeclaration() {"))
    }
}
