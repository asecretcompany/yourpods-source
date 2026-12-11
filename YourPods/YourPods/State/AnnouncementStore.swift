import Foundation
import Observation
import SwiftUI
import OSLog

/// The fetch gate's four inputs, read where the Get Started card reads them (`GetStartedCard`'s example row), so the gate and the
/// isolation note never see different values.
struct AnnouncementGateInputs: Equatable, Sendable {
    var firebaseSignedIn: Bool
    var ultraOnlyModeStored: Bool
    /// `UltraAccountResolver.host(of:)` of the active profile's address.
    var activeServerHost: String?
    var newsFromYourPodsOptIn: Bool
    /// `SettingsManager.showWhatsNewOnHome`. Not an input of `mayFetch` (the Get Started isolation note does not depend on it), but
    /// off, the card and its news are hidden, so the store makes no request (`AnnouncementStore.refreshIfDue()`).
    var showWhatsNewOnHome: Bool = true

    /// The inputs as `settings` holds them now: `hasSignedInFirebaseUser`, `ultraOnlyProfileID != nil`,
    /// `UltraAccountResolver.host(of: activeProfile?.baseUrl)`, `newsFromYourPodsOptIn` and `showWhatsNewOnHome`.
    @MainActor static func read(from settings: SettingsManager) -> AnnouncementGateInputs {
        AnnouncementGateInputs(firebaseSignedIn: settings.hasSignedInFirebaseUser,
                               ultraOnlyModeStored: settings.ultraOnlyProfileID != nil,
                               activeServerHost: UltraAccountResolver.host(of: settings.activeProfile?.baseUrl),
                               newsFromYourPodsOptIn: settings.newsFromYourPodsOptIn,
                               showWhatsNewOnHome: settings.showWhatsNewOnHome)
    }

    var mayFetch: Bool {
        AnnouncementFetchPolicy.mayFetch(firebaseSignedIn: firebaseSignedIn, ultraOnlyModeStored: ultraOnlyModeStored,
                                         activeServerHost: activeServerHost, newsFromYourPodsOptIn: newsFromYourPodsOptIn)
    }
}

/// The last good copy of each file, and when each was last fetched, on disk, one folder per site language (`en`, `de-de`, …): the
/// bytes as served (`whats-new.json`, `news.json`) under `directory`, and the clocks (`fetch-state.json`) under `stateDirectory`.
/// Plain files written atomically, never UserDefaults or the SwiftData store (so `safeSave()` does not apply). Reads and writes run
/// off the main actor.
struct AnnouncementCache: Sendable {
    /// Where the bytes live.
    let directory: URL
    /// Where the clocks live.
    let stateDirectory: URL

    /// Called after each file's bytes are staged, before `stage` returns. A test seam (it lets a test close the gate while a write
    /// is in flight); nil in the app.
    let didWrite: (@Sendable () async -> Void)?

    init(directory: URL, stateDirectory: URL? = nil, didWrite: (@Sendable () async -> Void)? = nil) {
        self.directory = directory
        self.stateDirectory = stateDirectory ?? directory
        self.didWrite = didWrite
    }

    /// The bytes in `Caches/Announcements` in the app's own container: they are re-downloadable, so the system may purge them, and
    /// the app then serves the snapshot until the file is next due. The clocks in `Application Support/YourPods/Announcements`, so a
    /// purge never makes the app fetch sooner than once a day.
    static var standard: AnnouncementCache {
        let files = FileManager.default
        let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first ?? files.temporaryDirectory
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? caches
        return AnnouncementCache(directory: caches.appendingPathComponent("Announcements", isDirectory: true),
                                 stateDirectory: support.appendingPathComponent("YourPods/Announcements", isDirectory: true))
    }

    /// When each file was last fetched, per site language.
    struct FetchState: Codable, Equatable, Sendable {
        struct Clock: Codable, Equatable, Sendable {
            var lastSuccess: Date?
            var lastFailure: Date?
        }
        var clocks: [String: Clock] = [:]
    }

    private static let stateFileName = "fetch-state.json"

    private func folder(_ segment: String?) -> URL {
        directory.appendingPathComponent(segment ?? "en", isDirectory: true)
    }

    @concurrent func read(_ file: AnnouncementFile, segment: String?) async -> Data? {
        try? Data(contentsOf: cachedFile(file, segment: segment))
    }

    private func cachedFile(_ file: AnnouncementFile, segment: String?) -> URL {
        folder(segment).appendingPathComponent(file.rawValue + ".json")
    }

    private func stagedFile(_ file: AnnouncementFile, segment: String?) -> URL {
        folder(segment).appendingPathComponent(file.rawValue + ".staged")
    }

    /// Writes `data` beside the cached copy, never over it: it takes the copy's place only through `commitStaged`, once the caller
    /// has checked it may still be used. An answer dropped meanwhile never replaces the last good copy.
    @concurrent func stage(_ data: Data, as file: AnnouncementFile, segment: String?) async throws {
        try FileManager.default.createDirectory(at: folder(segment), withIntermediateDirectories: true)
        try data.write(to: stagedFile(file, segment: segment), options: .atomic)
        await didWrite?()
    }

    /// Puts the staged bytes in place of the cached copy with one `rename(2)`. Synchronous on purpose: the caller checks the gate
    /// and commits with no suspension between, so the gate (which changes only on the main actor) cannot close in a gap. A single
    /// rename in the app's own container, not a write.
    func commitStaged(_ file: AnnouncementFile, segment: String?) throws {
        guard rename(stagedFile(file, segment: segment).path, cachedFile(file, segment: segment).path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Deletes the staged bytes of an answer that may not be used.
    @concurrent func discardStaged(_ file: AnnouncementFile, segment: String?) async {
        try? FileManager.default.removeItem(at: stagedFile(file, segment: segment))
    }

    private func stateFile(_ segment: String?) -> URL {
        stateDirectory.appendingPathComponent(segment ?? "en", isDirectory: true).appendingPathComponent(Self.stateFileName)
    }

    @concurrent func readState(segment: String?) async -> FetchState {
        guard let data = try? Data(contentsOf: stateFile(segment)),
              let state = try? JSONDecoder().decode(FetchState.self, from: data) else { return FetchState() }
        return state
    }

    @concurrent func writeState(_ state: FetchState, segment: String?) async throws {
        let file = stateFile(segment)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
}

/// What's New and News for the Home card: the bundled snapshot, or the last good copy fetched from
/// yourpods.app, and fresh copies when the fetch gate allows and a file is due.
///
/// What it serves is decided against the live gate at every read, not at the last refresh: the moment the gate closes (News from
/// YourPods turned off, a sign-out, a switch to Vault) news is gone and What's New is the snapshot, with no refresh. In the app the
/// gate reads observed settings, so a view reading `news` or `whatsNew` redraws when they change.
///
/// `refreshIfDue()` is the one entry point that fetches. Call it from a foreground trigger only (the scene becoming active, or the
/// listener turning News from YourPods on): never from background refresh, sync, or any hot path. It never throws and never surfaces
/// an error.
@MainActor @Observable final class AnnouncementStore {
    private nonisolated static let log = Logger(subsystem: "com.yourpods", category: "announcements")

    /// The What's New file to read highlights from. While the gate allows fetching: the last good fetched copy for this language when
    /// it has this build's release (`preferredWhatsNew`), otherwise the bundled snapshot. While it does not: the snapshot. Nil when
    /// there is neither. Available before the first refresh.
    var whatsNew: WhatsNewFile? {
        let key = languageKey
        let snapshot = bundled[key]
        guard gateInputs().mayFetch else { return snapshot }
        return Self.preferredWhatsNew(fetched: heldWhatsNew[key], snapshot: snapshot, appVersion: appVersion)
    }

    /// The last good News file for this language, only while the gate allows fetching. News is never bundled.
    var news: NewsFeed? {
        guard gateInputs().mayFetch else { return nil }
        return heldNews[languageKey]
    }

    /// A file fetched successfully is not fetched again for this long.
    static let successInterval: TimeInterval = 24 * 3600
    /// After a failed attempt, a file is not tried again for this long, so a broken network or a broken file is not retried on every
    /// foreground. A cancellation is not a failure.
    static let failureBackoff: TimeInterval = 3600
    /// The largest body accepted (`AnnouncementRequests.maximumBodyBytes`), checked here too, whatever transport delivered it.
    nonisolated static let maximumBodyBytes = AnnouncementRequests.maximumBodyBytes

    @ObservationIgnored private let gateInputs: @MainActor () -> AnnouncementGateInputs
    @ObservationIgnored private let languageCode: @MainActor () -> String
    @ObservationIgnored private let transport: any AnnouncementTransport
    @ObservationIgnored private let cache: AnnouncementCache
    @ObservationIgnored private let snapshot: @Sendable (_ segment: String?) -> Data?
    @ObservationIgnored private let now: @MainActor () -> Date
    /// This build's marketing version: a fetched What's New file is served only when it has this release.
    @ObservationIgnored private let appVersion: String
    /// Set from the start of a refresh until its end, so a second call while one runs makes no requests of its own.
    @ObservationIgnored private var isRefreshing = false
    /// A refresh was asked for while one ran: the running one goes round once more when it ends, so the request is not lost.
    @ObservationIgnored private var rerunRequested = false
    /// The clocks this process has seen, per site language folder, kept beside the disk so a cache that can't be written or was
    /// purged does not refetch early while the app runs.
    @ObservationIgnored private var heldClocks: [String: AnnouncementCache.FetchState] = [:]
    /// The last good copies, per site language folder: read from the disk cache or fetched, only while the gate was open. Served only
    /// while it is open (`whatsNew`, `news`).
    private var heldWhatsNew: [String: WhatsNewFile] = [:]
    private var heldNews: [String: NewsFeed] = [:]
    /// The bundled snapshot per site language folder, decoded once.
    private var bundled: [String: WhatsNewFile] = [:]
    @ObservationIgnored private var snapshotLoaded: Set<String> = []

    /// - Parameters:
    ///   - gateInputs: read at every read of `whatsNew` and `news` and before every request and every use of an answer
    ///     (`AnnouncementGateInputs.read(from:)` in the app), so turning the opt-in off hides news at once and stops the next request.
    ///   - languageCode: the app's language; picks the site language and the cache folder.
    ///   - transport: what requests go through; the app's own ephemeral session by default.
    ///   - cache: where the last good copies live.
    ///   - snapshot: the bundled What's New file for a site language segment (nil for English), or nil when the build has none.
    ///   - now: the clock.
    ///   - appVersion: this build's marketing version (`SettingsManager.bundleMarketingVersion` in the app). No default, so a test
    ///     never depends on the bundle's version.
    init(gateInputs: @escaping @MainActor () -> AnnouncementGateInputs,
         languageCode: @escaping @MainActor () -> String = { AnnouncementRequests.appLanguageCode },
         transport: any AnnouncementTransport = URLSessionAnnouncementTransport(),
         cache: AnnouncementCache,
         snapshot: @escaping @Sendable (_ segment: String?) -> Data? = { _ in nil },
         now: @escaping @MainActor () -> Date = Date.init,
         appVersion: String) {
        self.gateInputs = gateInputs
        self.appVersion = appVersion
        self.languageCode = languageCode
        self.transport = transport
        self.cache = cache
        self.snapshot = snapshot
        self.now = now
        loadSnapshotIfNeeded(segment: AnnouncementRequests.segment(forLanguage: languageCode()))
    }

    /// The site language folder of the app's language now.
    private var languageKey: String {
        AnnouncementRequests.segment(forLanguage: languageCode()) ?? "en"
    }

    /// Decodes the bundled snapshot for `segment` the first time it is asked for, and never again.
    private func loadSnapshotIfNeeded(segment: String?) {
        let key = segment ?? "en"
        guard !snapshotLoaded.contains(key) else { return }
        snapshotLoaded.insert(key)
        if let file = snapshot(segment).flatMap(WhatsNewFile.decode) { bundled[key] = file }
    }

    /// Fetches any file that is due, and runs once more if another refresh was asked for meanwhile.
    ///
    /// The foreground's refresh, held so that going to the background cancels the one actually in flight.
    @ObservationIgnored private var foregroundRefresh: Task<Void, Never>?
    /// Counts foreground refreshes, so one that ends late never clears a newer one.
    @ObservationIgnored private var foregroundRefreshNumber = 0
    /// The refresh the last background cancelled, which may still be winding down when the app is back.
    @ObservationIgnored private var cancelledRefresh: Task<Void, Never>?

    /// The app came to the foreground (the scene's `.active`): starts a refresh, or, while one still runs (active, inactive, active
    /// again), hands back that one. A refresh cancelled by a background that is still winding down is waited for first, so this one
    /// is not lost to `refreshIfDue`'s one-at-a-time rule. Returns the task.
    @discardableResult func appBecameActive() -> Task<Void, Never>? {
        if let foregroundRefresh { return foregroundRefresh }
        foregroundRefreshNumber += 1
        let number = foregroundRefreshNumber
        let previous = cancelledRefresh
        cancelledRefresh = nil
        let task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.refreshIfDue()
            self?.foregroundRefreshEnded(number)
        }
        foregroundRefresh = task
        return task
    }

    /// The app went to the background: the refresh in flight is cancelled, and nothing it gets afterwards is published or stamped.
    /// A second background with no foreground between keeps the refresh the first one cancelled, so the next foreground still
    /// waits for it.
    func appWentToBackground() {
        cancelHeldRefresh()
    }

    /// The listener turned News from YourPods off: the gate is already closed, so news is gone; the refresh in flight is cancelled
    /// as by a background, rather than left to finish and have its answer dropped.
    func newsFromYourPodsTurnedOff() {
        cancelHeldRefresh()
    }

    /// Cancels the held refresh and keeps it, so the next foreground waits for it to wind down. Nothing when none is held.
    private func cancelHeldRefresh() {
        guard let foregroundRefresh else { return }
        cancelledRefresh = foregroundRefresh
        foregroundRefresh.cancel()
        self.foregroundRefresh = nil
    }

    private func foregroundRefreshEnded(_ number: Int) {
        if number == foregroundRefreshNumber { foregroundRefresh = nil }
    }

    /// The gate (`AnnouncementFetchPolicy.mayFetch`, and What's New on for Home) is asked first, every time, and again after every
    /// wait: before each request, before each answer is used and after each write. When it says no, no further request of any kind is made and nothing more is
    /// published. When it allows, the cached copies are read, then each file is fetched if it last succeeded 24 hours ago or more
    /// (or never) and did not fail within the back-off. Only an HTTP 200 whose body decodes as a usable file is cached and served;
    /// anything else keeps the last good copy (else the snapshot) and logs once.
    func refreshIfDue() async {
        guard !isRefreshing else {
            rerunRequested = true
            Self.log.debug("⟦ANNOUNCE⟧ refresh asked while one runs: it runs again when that one ends")
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        repeat {
            rerunRequested = false
            await refreshOnce()
        } while rerunRequested && !Task.isCancelled
    }

    private func refreshOnce() async {
        let segment = AnnouncementRequests.segment(forLanguage: languageCode())
        let key = segment ?? "en"
        loadSnapshotIfNeeded(segment: segment)
        guard gateIsOpen() else { return }

        if heldWhatsNew[key] == nil || heldNews[key] == nil {
            var cached: [DecodedAnnouncement] = []
            for file in AnnouncementFile.allCases {
                if let data = await cache.read(file, segment: segment), let decoded = await Self.decode(data, as: file) {
                    cached.append(decoded)
                }
            }
            guard gateIsOpen() else { return }
            for decoded in cached {
                switch decoded {
                case .whatsNew(let file) where heldWhatsNew[key] == nil: heldWhatsNew[key] = file
                case .news(let feed) where heldNews[key] == nil: heldNews[key] = feed
                default: break
                }
            }
        }
        let diskState = await cache.readState(segment: segment)
        guard gateIsOpen() else { return }

        var state = heldClocks[key] ?? diskState
        let stateBefore = state
        // When the gate closes mid-loop the loop stops, but what already succeeded keeps its stamp: the clocks are saved below.
        fetching: for file in AnnouncementFile.allCases where isDue(state.clocks[file.rawValue], at: now()) {
            guard !Task.isCancelled, let url = AnnouncementRequests.url(for: file, segment: segment) else { break }
            guard gateIsOpen() else { break fetching }
            let outcome = await fetch(file, from: url, segment: segment)
            guard gateIsOpen(), !Task.isCancelled else { break fetching }
            switch outcome {
            case .success(let data, let decoded):
                var staged = false
                do {
                    try await cache.stage(data, as: file, segment: segment)
                    staged = true
                } catch {
                    Self.log.error("⟦ANNOUNCE⟧ \(file.rawValue, privacy: .public) fetched but not cached: \(error.localizedDescription, privacy: .public)")
                }
                // Checked and committed with no wait between: bytes the gate closed on never replace the last good copy.
                guard gateIsOpen(), !Task.isCancelled else {
                    if staged { await cache.discardStaged(file, segment: segment) }
                    break fetching
                }
                if staged {
                    do {
                        try cache.commitStaged(file, segment: segment)
                    } catch {
                        Self.log.error("⟦ANNOUNCE⟧ \(file.rawValue, privacy: .public) fetched but not cached: \(error.localizedDescription, privacy: .public)")
                    }
                }
                apply(decoded, key: key)
                state.clocks[file.rawValue] = .init(lastSuccess: now(), lastFailure: nil)
            case .failure(let reason):
                Self.log.notice("⟦ANNOUNCE⟧ \(file.rawValue, privacy: .public) not updated (\(reason, privacy: .public)); keeping the last good copy")
                state.clocks[file.rawValue, default: .init()].lastFailure = now()
            case .cancelled:
                Self.log.debug("⟦ANNOUNCE⟧ refresh cancelled; keeping the last good copy")
                break fetching
            }
        }
        heldClocks[key] = state
        guard state != stateBefore else { return }
        do {
            try await cache.writeState(state, segment: segment)
        } catch {
            Self.log.error("⟦ANNOUNCE⟧ fetch times not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The What's New file to serve: `fetched` (the last good copy from yourpods.app) when it has the release of `appVersion`
    /// (compared numerically), otherwise `snapshot`. The site publishes a release only once that build is on the App Store, so a
    /// fetched file can lack the release this build bundles; it must not hide the snapshot that has it.
    static func preferredWhatsNew(fetched: WhatsNewFile?, snapshot: WhatsNewFile?, appVersion: String) -> WhatsNewFile? {
        guard let fetched,
              fetched.releases.contains(where: { WhatsNewVisibility.compare($0.version, appVersion) == .orderedSame }) else { return snapshot }
        return fetched
    }

    /// A usable file, decoded.
    enum DecodedAnnouncement: Sendable {
        case whatsNew(WhatsNewFile)
        case news(NewsFeed)
    }

    /// `data` decoded as `file`, off the main actor, or nil when it is not a usable file of that kind. The one place a fetched or
    /// cached body is decoded.
    @concurrent nonisolated static func decode(_ data: Data, as file: AnnouncementFile) async -> DecodedAnnouncement? {
        switch file {
        case .whatsNew: WhatsNewFile.decode(data).map(DecodedAnnouncement.whatsNew)
        case .news: NewsFeed.decode(data).map(DecodedAnnouncement.news)
        }
    }

    private enum Outcome {
        case success(Data, DecodedAnnouncement)
        case failure(String)
        case cancelled
    }

    /// One GET of `file`. Success only for HTTP 200 with a body of at most `maximumBodyBytes` that decodes as a usable file of that
    /// kind.
    private func fetch(_ file: AnnouncementFile, from url: URL, segment: String?) async -> Outcome {
        let answer: (Data, URLResponse)
        do {
            answer = try await transport.data(for: AnnouncementRequests.request(for: url, segment: segment))
        } catch is CancellationError {
            return .cancelled
        } catch let error as URLError where error.code == .cancelled {
            return .cancelled
        } catch let tooLarge as AnnouncementBodyTooLarge {
            return .failure("the body is \(tooLarge.bytes) bytes or more, over the limit")
        } catch {
            return Task.isCancelled ? .cancelled : .failure(error.localizedDescription)
        }
        let (data, response) = answer
        guard AnnouncementRequests.isAnswer(response, to: url) else { return .failure("the answer came from another address") }
        let status = (response as? HTTPURLResponse)?.statusCode
        guard status == 200 else { return .failure("HTTP \(status ?? -1)") }
        guard data.count <= Self.maximumBodyBytes else { return .failure("the body is \(data.count) bytes, over the limit") }
        guard let decoded = await Self.decode(data, as: file) else { return .failure("the body is not a usable \(file.rawValue) file") }
        return .success(data, decoded)
    }

    private func apply(_ decoded: DecodedAnnouncement, key: String) {
        switch decoded {
        case .whatsNew(let file): heldWhatsNew[key] = file
        case .news(let feed): heldNews[key] = feed
        }
    }

    /// Whether the store may fetch now: the fetch gate is open and What's New is on for Home (off, nothing the files hold is shown,
    /// so nothing is requested). Logs when it may not.
    private func gateIsOpen() -> Bool {
        let inputs = gateInputs()
        guard inputs.mayFetch else {
            Self.log.debug("⟦ANNOUNCE⟧ no fetch: no YourPods account and News from YourPods is off; serving the snapshot")
            return false
        }
        guard inputs.showWhatsNewOnHome else {
            Self.log.debug("⟦ANNOUNCE⟧ no fetch: What's New is off on Home")
            return false
        }
        return true
    }

    /// Due unless it succeeded less than `successInterval` ago or failed less than `failureBackoff` ago. A stamp in the future (the
    /// clock was set back) does not hold a file back.
    private func isDue(_ clock: AnnouncementCache.FetchState.Clock?, at now: Date) -> Bool {
        func within(_ stamp: Date?, _ interval: TimeInterval) -> Bool {
            guard let stamp else { return false }
            let age = now.timeIntervalSince(stamp)
            return age >= 0 && age < interval
        }
        return !within(clock?.lastSuccess, Self.successInterval) && !within(clock?.lastFailure, Self.failureBackoff)
    }
}

private struct AnnouncementStoreKey: EnvironmentKey {
    static let defaultValue: AnnouncementStore? = nil
}

extension EnvironmentValues {
    var announcementStore: AnnouncementStore? {
        get { self[AnnouncementStoreKey.self] }
        set { self[AnnouncementStoreKey.self] = newValue }
    }
}
