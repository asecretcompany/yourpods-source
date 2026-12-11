import XCTest

/// Light structural guards for the macOS-only environment-trap fixes
/// (glass environment-trap audit follow-up).
///
/// On macOS, `.sheet` / `.fullScreenCover` open *separate windows* that do NOT
/// inherit `@Observable` environments (see `AppEnvironmentModifier.swift`). A
/// presentation must therefore inject every manager its content reads, or the
/// first `@Environment(Manager.self)` read traps (`EXC_BREAKPOINT`). These traps
/// are not reproducible on the iOS simulator (iOS sheets inherit), so the
/// call-site invariant is asserted structurally — same approach as
/// `StartupOverlayEnvironmentTests`.
final class MacSheetEnvironmentInjectionTests: XCTestCase {

    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The `lineCount` lines starting at the first line containing `marker`.
    private func window(after marker: String, in source: String, lineCount: Int = 10) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let idx = lines.firstIndex(where: { $0.contains(marker) }) else { return nil }
        return lines[idx..<min(idx + lineCount, lines.count)].joined(separator: "\n")
    }

    func test_libraryView_episodeDetailSheet_injectsRequiredManagers() throws {
        let src = try source("YourPods/YourPods/Views/LibraryView.swift")
        guard let block = window(after: ".sheet(item: $episodeDetailItem)", in: src) else {
            return XCTFail("EpisodeDetailSheet presentation not found in LibraryView")
        }
        for inj in [".environment(settingsManager)", ".environment(playerManager)",
                    ".environment(podcastManager)", ".environment(downloadManager)",
                    ".environment(navigationState)"] {
            XCTAssertTrue(block.contains(inj),
                "LibraryView's EpisodeDetailSheet must inject \(inj) — macOS sheets don't inherit @Observable env")
        }
    }

    func test_libraryView_moveToGroupSheet_presentsTheSelectedPodcast() throws {
        let src = try source("YourPods/YourPods/Views/LibraryView.swift")
        let block = try XCTUnwrap(window(after: ".sheet(item: $moveToGroupPodcast)", in: src, lineCount: 5),
            "Opening Move to Group must require a selected podcast so the picker has content")
        XCTAssertTrue(block.contains("{ podcast in"))
        XCTAssertTrue(block.contains("MoveToGroupSheet(podcast: podcast, groups: groups)"))
    }

    func test_libraryView_moveToGroupSheets_injectPodcastManager() throws {
        let src = try source("YourPods/YourPods/Views/LibraryView.swift")
        for marker in ["MoveToGroupSheet(podcast:", "BulkMoveToGroupSheet("] {
            guard let block = window(after: marker, in: src, lineCount: 12) else {
                return XCTFail("\(marker) presentation not found in LibraryView")
            }
            XCTAssertTrue(block.contains(".environment(podcastManager)"),
                "\(marker) must inject podcastManager — read at the sheet root on macOS")
        }
    }

    /// entitlements-1: the transcript sheet reaches Mac Unlock through a plain environment key, not an @Observable manager. Reading
    /// `MacUnlockPresenter` from the sheet would make every presenter of the sheet inject it (macOS sheets inherit no @Observable
    /// environment) or trap, which is the cascade `MacSheetEnvironmentSweepTests` guards. The presenters pass the key on instead.
    func test_transcriptSheet_readsTheUnlockHostThroughAKey_andItsPresentersPassItOn() throws {
        let sheet = try source("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(sheet.contains("@Environment(\\.macUnlockSheetHost)"))
        XCTAssertFalse(sheet.contains("@Environment(MacUnlockPresenter.self)"))
        for path in ["YourPods/YourPods/Views/PlayerView.swift", "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
                     "YourPods/YourPods/Views/EpisodeDetailSheet.swift"] {
            let src = try source(path)
            guard let block = window(after: "TranscriptListSheet(", in: src, lineCount: 40) else {
                return XCTFail("TranscriptListSheet presentation not found in \(path)")
            }
            XCTAssertTrue(block.contains(".environment(\\.macUnlockSheetHost, macUnlockHost)"),
                          "\(path) must pass the unlock host on to the transcript sheet it presents")
        }
    }

    /// The Mac has all native translation tools available to users. The reader's Transcript Tools menu
    /// (search, Live Captions, save original, Mac Extras export) draws only when `\.transcriptTools` is non-nil, and it is seeded
    /// only at the scene roots. Every hop that passes the transcript facade on toward a reader passes the tools beside it, so no
    /// macOS sheet window on the way to `TranscriptListSheet` leaves the menu out.
    func test_everyPresentationPassingTheTranscriptFacade_alsoPassesTheTranscriptTools() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods")
        let facade = ".environment(\\.transcriptPresentation, transcriptPresentation)"
        let tools = ".environment(\\.transcriptTools, transcriptTools)"
        var sites = 0
        var missing: [String] = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && $0.lastPathComponent != "YourPodsApp.swift" } ?? []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains(facade) {
                sites += 1
                let near = lines[max(0, i - 8)..<min(lines.count, i + 9)].joined(separator: "\n")
                if !near.contains(tools) { missing.append("\(file.lastPathComponent):\(i + 1)") }
            }
        }
        XCTAssertGreaterThanOrEqual(sites, 20, "the scan must find the facade's forwarding sites, or it passes vacuously")
        XCTAssertEqual(missing, [], "these presentations pass the transcript facade on but not the transcript tools")
        for path in ["YourPods/YourPods/Views/PlayerView.swift", "YourPods/YourPods/Views/Components/NowPlayingBar.swift",
                     "YourPods/YourPods/Views/EpisodeDetailSheet.swift"] {
            let src = try source(path)
            guard let block = window(after: "TranscriptListSheet(", in: src, lineCount: 40) else {
                return XCTFail("TranscriptListSheet presentation not found in \(path)")
            }
            XCTAssertTrue(block.contains(tools), "\(path) must pass the transcript tools on to the transcript sheet it presents")
        }
    }

    func test_nowPlayingBar_sleepTimerSheet_injectsSettings() throws {
        let src = try source("YourPods/YourPods/Views/Components/NowPlayingBar.swift")
        guard let block = window(after: "SleepTimerSheet(", in: src) else {
            return XCTFail("SleepTimerSheet presentation not found in NowPlayingBar")
        }
        XCTAssertTrue(block.contains(".environment(settings)"),
            "SleepTimerSheet presentation must inject settings (its glass capsules + future direct reads) for macOS")
    }

    /// Tip 2 sits inside both speed sheets (`SpeedForEpisodeTipRow`). Its host reads `PodcastManager`, and its "Show Settings"
    /// opens `PodcastSettingsSheet` from inside the speed sheet, which hands that sheet `\.ultraStore`, `\.savedListLibrary`
    /// and `SettingsManager` from the speed sheet's own environment. A Mac sheet is a window that inherits nothing, so each
    /// presentation passes all of them on, and its presenter holds the two keys to pass.
    @MainActor
    func test_speedPickerSheets_injectWhatTheTipRowAndItsSettingsSheetRead() throws {
        let presenters: [(path: String, sheet: String)] = [
            ("YourPods/YourPods/Views/PlayerView.swift", "SpeedPickerView"),
            ("YourPods/YourPods/Views/Components/NowPlayingBar.swift", "SpeedPickerSheet"),
        ]
        let wanted = [".environment(settings)", ".environment(playerManager)", ".environment(podcastManager)",
                      ".environment(\\.ultraStore,ultraStore)", ".environment(\\.savedListLibrary,savedListLibrary)"]
        for (path, sheet) in presenters {
            let text = try source(path)
            // Comments blanked: a comment line between two modifiers ends the chain walk.
            let uncommented = String(SourceScanning.masked(text, keepStrings: true))
            let chains = try EpisodeDetailSheetEnvironmentParityTests
                .modifierChains(afterConstructorCall: "\(sheet)(", in: uncommented)
                .map { $0.filter { !$0.isWhitespace } }
            XCTAssertEqual(chains.count, 1, "\(path) presents \(sheet) once")
            for chain in chains {
                for injection in wanted {
                    XCTAssertTrue(chain.contains(injection), "\(path): \(sheet) must inject \(injection)")
                }
            }
            let declarations = String(SourceScanning.masked(text)).filter { !$0.isWhitespace }
            for read in ["@Environment(\\.ultraStore)privatevarultraStore", "@Environment(\\.savedListLibrary)privatevarsavedListLibrary"] {
                XCTAssertTrue(declarations.contains(read), "\(path) must read \(read) in its own scope to pass it on")
            }
        }
    }

    /// The plan screen (`ProPaywallView`) reads `UltraOfferModel`, optionally, for its Ultra card (Choose Pro or Ultra). An
    /// optional read never traps, so the sweep below does not ask for it; but a sheet that does not hand the model over shows no Ultra
    /// card wherever the sheet inherits nothing. Both presenters of the plan screen pass it on: Settings' plan row and the onboarding
    /// Pro offer. Each block stops at the next presentation, so a later sheet's injection cannot stand in for this one.
    func test_proPaywall_sheets_injectTheUltraOfferModel() throws {
        let presenters: [(path: String, marker: String)] = [
            ("YourPods/YourPods/Views/Components/ProNudgeRow.swift", ".sheet(isPresented: $showPaywall"),
            ("YourPods/YourPods/Views/SyncSetup/SyncSetupView.swift", ".sheet(isPresented: proOfferPresented)"),
        ]
        for presenter in presenters {
            let src = try source(presenter.path)
            guard let window = window(after: presenter.marker, in: src, lineCount: 40) else {
                XCTFail("\(presenter.marker) not found in \(presenter.path)")
                continue
            }
            let lines = window.components(separatedBy: "\n")
            let block = ([lines[0]] + lines.dropFirst().prefix { !$0.contains(".sheet(") }).joined(separator: "\n")
            XCTAssertTrue(block.contains("ProPaywallView("), "\(presenter.path): the block is not the plan screen's sheet")
            XCTAssertTrue(block.contains(".environment(ultraOfferModel)"),
                          "\(presenter.path): the plan screen's sheet must pass the Ultra offer model on")
        }
    }
}

// MARK: - Whole-app sweep

/// Sweeps *every* `.sheet` / `.fullScreenCover` / `.popover` in the app and
/// checks it against what its content actually reads, rather than pinning a
/// handful of call sites by hand as `MacSheetEnvironmentInjectionTests` above
/// does.
///
/// Why this exists: the hand-pinned tests only cover the sites that had already
/// crashed. The chapters/transcript sheets (a macOS crash in 26.9.0)
/// were the *same* defect at sites nobody had listed yet — `ChapterListSheet`
/// reads `@Environment(PodcastManager.self)`, all four of its presenters
/// injected nothing, and the read trapped the instant the sheet window was
/// built (`SheetBridge.contingentlyPresent` → `PresentationHostingController
/// .init` → `EnvironmentValues.subscript.getter` → `_assertionFailure`). A
/// per-site list cannot catch the site that is added tomorrow; a sweep can.
///
/// The check is transitive: a sheet root that injects only what *it* reads
/// still traps when a descendant in the same sheet window reads a manager the
/// presenter never handed over.
final class MacSheetEnvironmentSweepTests: XCTestCase {

    /// The `@Observable` managers seeded once at the app root
    /// (`YourPodsApp.swift`). A macOS sheet/cover window inherits *none* of
    /// them, so each must be re-injected at every presentation whose content
    /// reads it.
    private static let managers: Set<String> = [
        "SettingsManager", "PodcastManager", "PlayerManager", "DownloadManager",
        "SleepTimerManager", "NavigationState", "SubscriptionManager",
        "ChapterCoordinator", "AudioManager", "NetworkMonitor", "EntitlementStore",
        "MacFeatureGate", "MacUnlockPresenter", "MacMenuBarLifecycle"
    ]

    /// `injectAppEnvironment(…)` argument label → manager type.
    private static let injectionLabels: [String: String] = [
        "settings": "SettingsManager", "podcastManager": "PodcastManager",
        "playerManager": "PlayerManager", "downloadManager": "DownloadManager",
        "sleepTimer": "SleepTimerManager", "navigationState": "NavigationState"
    ]

    private static let presenters = [".sheet(", ".fullScreenCover(", ".popover("]

    // MARK: - Model

    private struct AppSources {
        /// type → managers it reads directly via `@Environment(T.self)`
        var reads: [String: Set<String>] = [:]
        /// type → view types it constructs in its own body
        var builds: [String: Set<String>] = [:]
        /// file path → (property name → manager type it holds)
        var propertyTypes: [String: [String: String]] = [:]
        /// file path → source with whole-line comments stripped
        var source: [String: String] = [:]
        /// file path → (view-builder helper name → its body)
        ///
        /// A presentation whose content is `modalDestinationContent(for:)`
        /// constructs no view type at the call site, so without this the sweep
        /// reads it as presenting nothing and skips it entirely.
        var builders: [String: [String: String]] = [:]

        /// Every manager read by `type` or anything it renders. Cycle-guarded:
        /// view graphs recurse (a row presents a sheet that shows the row).
        func transitiveReads(of type: String, seen: inout Set<String>) -> Set<String> {
            guard seen.insert(type).inserted else { return [] }
            var out = reads[type] ?? []
            for child in builds[type] ?? [] where reads[child] != nil || builds[child] != nil {
                out.formUnion(transitiveReads(of: child, seen: &seen))
            }
            return out
        }
    }

    // MARK: - The sweep

    func test_everyPresentation_injectsTheManagersItsContentReads() throws {
        let app = try Self.scanAppSources()
        var violations: [String] = []

        for (path, src) in app.source.sorted(by: { $0.key < $1.key }) {
            for block in Self.presentationBlocks(in: src) {
                var needed: Set<String> = []
                for type in Self.renderedTypes(in: block.body, path: path, app: app)
                where app.reads[type] != nil {
                    var seen: Set<String> = []
                    needed.formUnion(app.transitiveReads(of: type, seen: &seen))
                }
                guard !needed.isEmpty else { continue }

                let injected = Self.injectedManagers(in: block.body,
                                                     propertyTypes: app.propertyTypes[path] ?? [:])
                let missing = needed.subtracting(injected).sorted()
                guard !missing.isEmpty else { continue }
                violations.append("\(path):\(block.line) \(block.kind) — missing \(missing.joined(separator: ", "))")
            }
        }

        XCTAssertTrue(violations.isEmpty, """
            \(violations.count) presentation(s) do not inject a manager their content reads. \
            On macOS a sheet/cover is a separate window that inherits no `@Observable` \
            environment, so the first such read traps (EXC_BREAKPOINT). Add \
            `.environment(<manager>)` inside the presentation closure:
            \(violations.joined(separator: "\n"))
            """)
    }

    /// Guards the sweep itself: if the scanner silently stopped finding
    /// presentations (a parser regression, a moved source root), the test above
    /// would pass vacuously — the failure mode this whole file exists to avoid.
    func test_sweep_findsThePresentationsItIsMeantToCheck() throws {
        let app = try Self.scanAppSources()
        XCTAssertGreaterThan(app.source.count, 100, "app source scan found suspiciously few files")
        XCTAssertNotNil(app.reads["ChapterListSheet"]?.contains("PodcastManager"),
                        "scanner no longer sees ChapterListSheet's @Environment reads")

        let total = app.source.values.reduce(0) { $0 + Self.presentationBlocks(in: $1).count }
        XCTAssertGreaterThan(total, 20, "scanner found \(total) presentation blocks — parser regression?")
    }

    /// The two things the sweep was blind to until a later 26.9.0 build, each pinned
    /// so a parser regression shows up here rather than as a Mac crash report.
    ///
    /// A macOS 27.0 crash in 26.9.0 was `ContentView`'s
    /// `.sheet(item: $nav.modalDestination)`: its content is a *function call*,
    /// `modalDestinationContent(for:)`, so the old scanner saw no constructed
    /// view, computed an empty required set, and skipped the one presentation
    /// in the app that injected nothing at all.
    func test_sweep_resolvesBuilderHelpersAndPrivateStructs() throws {
        let app = try Self.scanAppSources()

        let contentView = "YourPods/YourPods/Views/ContentView.swift"
        let helper = try XCTUnwrap(app.builders[contentView]?["modalDestinationContent"],
                                   "scanner no longer indexes ContentView's view-builder helpers")
        XCTAssertTrue(helper.contains("tabContent"),
                      "modalDestinationContent's body was mis-parsed")

        let src = try XCTUnwrap(app.source[contentView])
        let modal = try XCTUnwrap(Self.presentationBlocks(in: src)
            .first { $0.body.contains("modalDestinationContent") },
                                  "the modal-destination presentation is no longer found")
        let rendered = Self.renderedTypes(in: modal.body, path: contentView, app: app)
        for destination in ["QueueView", "LibraryView", "NowPlayingBar"] {
            XCTAssertTrue(rendered.contains(destination),
                          "\(destination) renders inside the modal-destination sheet but the scanner can't see it")
        }

        XCTAssertEqual(app.reads["SpeedPickerSheet"]?.contains("PlayerManager"), true,
                       "a `private struct` sheet root's @Environment reads are invisible to the scanner again")
    }

    /// `@Environment(T.self) var x: T?` reads nil when nothing was injected and never traps, so a view that reads a manager that way
    /// needs no injection from a sheet. The sweep must not count it, and must still count the required form.
    func test_sweep_countsARequiredEnvironmentRead_butNotAnOptionalOne() {
        var app = AppSources()
        Self.ingest("""
        struct RequiredReader: View {
            @Environment(MacMenuBarLifecycle.self) private var lifecycle
        }
        struct OptionalReader: View {
            @Environment(MacMenuBarLifecycle.self) private var lifecycle: MacMenuBarLifecycle?
        }
        struct SpacedOptionalReader: View {
            @Environment(NavigationState.self) var navigation : NavigationState?
        }
        """, path: "planted.swift", into: &app)
        XCTAssertEqual(app.reads["RequiredReader"], ["MacMenuBarLifecycle"])
        XCTAssertEqual(app.reads["OptionalReader"], [], "an optional read cannot trap")
        XCTAssertEqual(app.reads["SpacedOptionalReader"], [])
    }

    func test_menuBarSettingsUsesSceneOwnedPresenterAndInjectedLifecycleAndPurchaseProvider() throws {
        let sources = try Self.scanAppSources()
        let scene = try XCTUnwrap(sources.source["YourPods/YourPods/YourPodsApp.swift"])
        let window = try XCTUnwrap(sources.source["YourPods/YourPods/Mac/MacSettingsWindow.swift"])
        XCTAssertTrue(scene.contains(".environment(macMenuBarLifecycle)"))
        XCTAssertTrue(scene.contains(".macUnlockSheet(context: .settingsWindow, presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)"))
        XCTAssertTrue(window.contains("requestCallback(for: .settingsWindow)"))
        XCTAssertNotNil(sources.source["YourPodsMenuBarKit/Settings/BarPreview.swift"])
        XCTAssertEqual(sources.reads["MenuBarSettingsView"], ["SettingsManager", "PlayerManager", "PodcastManager", "MacFeatureGate", "MacMenuBarLifecycle"])
    }

    // MARK: - Scanning

    private static func scanAppSources() throws -> AppSources {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var app = AppSources()
        for relativeRoot in ["YourPods/YourPods", "YourPodsMenuBarKit"] {
            let root = repo.appendingPathComponent(relativeRoot)
            let walker = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            var count = 0
            for case let url as URL in walker where url.pathExtension == "swift" {
                count += 1
                let raw = try String(contentsOf: url, encoding: .utf8)
                let path = url.path.replacingOccurrences(of: repo.path + "/", with: "")
                let src = stripLineComments(raw)
                app.source[path] = src
                app.builders[path] = builderBodies(in: src)
                ingest(src, path: path, into: &app)
            }
            XCTAssertGreaterThan(count, 20, "source sweep root must be populated: \(relativeRoot)")
        }
        return app
    }

    /// Whole-line `//` and `///` comments only — doc comments show sample
    /// `.sheet { … }` code (see `AppEnvironmentModifier.swift`) that would
    /// otherwise scan as a real presentation.
    private static func stripLineComments(_ src: String) -> String {
        src.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : $0 }
            .joined(separator: "\n")
    }

    private static func ingest(_ src: String, path: String, into app: inout AppSources) {
        var current: String?
        var properties: [String: String] = [:]

        for line in src.components(separatedBy: "\n") {
            if let name = declaredStructName(in: line) {
                current = name
                app.reads[name] = app.reads[name] ?? []
                app.builds[name] = app.builds[name] ?? []
                continue
            }
            guard let owner = current else { continue }

            if let (name, type) = managerProperty(in: line) {
                properties[name] = type
                if line.contains("@Environment("), !isOptionalEnvironmentRead(line) { app.reads[owner, default: []].insert(type) }
            }
            app.builds[owner, default: []].formUnion(constructedTypes(in: line))
        }
        app.propertyTypes[path] = properties
    }

    /// `@Environment(T.self) var x: T?`: absent from the environment it reads nil instead of trapping, so a sheet that injects nothing
    /// is safe for it. Only the optional form counts; a bare `var x` or `var x: T` is a required read.
    private static func isOptionalEnvironmentRead(_ line: String) -> Bool {
        line.range(of: #"\bvar\s+\w+\s*:\s*\w+\?"#, options: .regularExpression) != nil
    }

    /// Access modifiers a declaration may carry ahead of `struct` / `func` /
    /// `var`.
    private static let declModifiers: Set<Substring> = [
        "private", "fileprivate", "internal", "public", "package", "final", "static"
    ]

    /// `struct Name`, behind any modifiers.
    ///
    /// The modifiers matter: this used to accept only `struct` and
    /// `public struct`, so every `private struct` sheet root — `SpeedPickerSheet`,
    /// `MoveToGroupSheet` and others — was never registered
    /// under its own name. Its `@Environment` reads were filed against whatever
    /// struct was declared above it, and a presentation constructing it found
    /// no `reads` entry and was skipped.
    private static func declaredStructName(in line: String) -> String? {
        let tokens = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
        var i = 0
        while i < tokens.count, declModifiers.contains(tokens[i]) { i += 1 }
        guard i < tokens.count, tokens[i] == "struct", i + 1 < tokens.count else { return nil }
        let name = tokens[i + 1].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
        return name.isEmpty ? nil : String(name)
    }

    // MARK: - View-builder helpers

    /// Every `-> some View` helper in a file, keyed by name.
    ///
    /// Keyed by name alone, not by owning type: two helpers sharing a name in
    /// one file over-approximate what a presentation renders, which can only
    /// add a manager to the required set, never drop one.
    private static func builderBodies(in src: String) -> [String: String] {
        let chars = Array(src)
        var out: [String: String] = [:]
        var lineStart = 0
        for i in 0...chars.count where i == chars.count || chars[i] == "\n" {
            defer { lineStart = i + 1 }
            guard let name = declaredBuilderName(in: String(chars[lineStart..<i])),
                  let open = (lineStart..<chars.count).first(where: { chars[$0] == "{" })
            else { continue }
            // The signature between the declaration and its opening brace must
            // actually promise a view, and must not run away across the file —
            // `var showSheet = false` has no body, and the next `{` in the file
            // belongs to something else entirely.
            let signature = String(chars[lineStart..<open])
            guard signature.contains("some View"),
                  signature.components(separatedBy: "\n").count <= 5,
                  let body = bracedBody(in: chars, from: open)
            else { continue }
            out[name] = body
        }
        return out
    }

    /// `func name(` / `var name:` with a lower-camel name, behind modifiers and
    /// attributes (`@ViewBuilder`) only.
    private static func declaredBuilderName(in line: String) -> String? {
        let tokens = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard let keyword = tokens.firstIndex(where: { $0 == "func" || $0 == "var" }),
              keyword + 1 < tokens.count else { return nil }
        for token in tokens[..<keyword]
        where !(declModifiers.contains(token) || token.hasPrefix("@")) { return nil }
        let name = tokens[keyword + 1].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
        guard let first = name.first, first.isLowercase else { return nil }
        return String(name)
    }

    /// The brace-matched block starting at `open`.
    private static func bracedBody(in chars: [Character], from open: Int) -> String? {
        var depth = 0
        var i = open
        while i < chars.count {
            if chars[i] == "{" { depth += 1 }
            if chars[i] == "}" {
                depth -= 1
                if depth == 0 { return String(chars[open...i]) }
            }
            i += 1
        }
        return nil
    }

    /// Every view type a presentation's content renders: what the closure
    /// constructs itself, plus what the view-builder helpers it calls
    /// construct, transitively through further helper calls.
    private static func renderedTypes(in block: String, path: String, app: AppSources) -> Set<String> {
        var out = constructedTypes(in: block)
        var pending = builderCalls(in: block)
        var seen: Set<String> = []
        while let name = pending.popFirst() {
            guard seen.insert(name).inserted,
                  let body = app.builders[path]?[name] else { continue }
            out.formUnion(constructedTypes(in: body))
            pending.formUnion(builderCalls(in: body))
        }
        return out
    }

    /// Lower-camel `name(` calls — the same disqualifying rule as
    /// `constructedTypes`, so `.padding(` and `foo.bar(` are not helper calls.
    private static func builderCalls(in text: String) -> Set<String> {
        let chars = Array(text)
        let isIdent: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "_" }
        var found: Set<String> = []
        var i = 0
        while i < chars.count {
            guard chars[i].isLowercase else { i += 1; continue }
            if i > 0, isIdent(chars[i - 1]) || chars[i - 1] == "." || chars[i - 1] == "$" {
                while i < chars.count, isIdent(chars[i]) { i += 1 }
                continue
            }
            var j = i
            while j < chars.count, isIdent(chars[j]) { j += 1 }
            if j < chars.count, chars[j] == "(" { found.insert(String(chars[i..<j])) }
            i = max(j, i + 1)
        }
        return found
    }

    /// `@Environment(T.self) … var name`, `let name: T`, `var name: T`,
    /// `@Bindable var name: T` — restricted to the app-root managers.
    private static func managerProperty(in line: String) -> (String, String)? {
        var type: String?
        if let envRange = line.range(of: "@Environment("),
           let dotSelf = line.range(of: ".self)", range: envRange.upperBound..<line.endIndex) {
            type = String(line[envRange.upperBound..<dotSelf.lowerBound])
        } else if let colon = line.range(of: ": ") {
            let candidate = line[colon.upperBound...].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            type = String(candidate)
        }
        guard let type, managers.contains(type) else { return nil }

        // property name: the identifier after `var`/`let`
        let tokens = line.replacingOccurrences(of: ":", with: " ").split(separator: " ")
        guard let keyword = tokens.firstIndex(where: { $0 == "var" || $0 == "let" }),
              keyword + 1 < tokens.count else { return nil }
        let name = tokens[keyword + 1].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
        return name.isEmpty ? nil : (String(name), type)
    }

    /// Type names appearing as `TypeName(` — i.e. constructed, not merely
    /// mentioned. A leading `.` or identifier character disqualifies the match
    /// so `.environment(x)` and `Foo.Bar(` do not read as constructions of
    /// something else.
    private static func constructedTypes(in text: String) -> Set<String> {
        let chars = Array(text)
        var found: Set<String> = []
        var i = 0
        while i < chars.count {
            let isIdent: (Character) -> Bool = { $0.isLetter || $0.isNumber || $0 == "_" }
            guard chars[i].isUppercase else { i += 1; continue }
            if i > 0, isIdent(chars[i - 1]) || chars[i - 1] == "." {
                while i < chars.count, isIdent(chars[i]) { i += 1 }
                continue
            }
            var j = i
            while j < chars.count, isIdent(chars[j]) { j += 1 }
            if j < chars.count, chars[j] == "(" { found.insert(String(chars[i..<j])) }
            i = max(j, i + 1)
        }
        return found
    }

    /// Managers handed to a presentation's content, via `.environment(name)` or
    /// `injectAppEnvironment(label: …)`.
    private static func injectedManagers(in block: String, propertyTypes: [String: String]) -> Set<String> {
        var injected: Set<String> = []
        var rest = Substring(block)
        while let call = rest.range(of: ".environment(") {
            let arg = rest[call.upperBound...].prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            if let type = propertyTypes[String(arg)] { injected.insert(type) }
            rest = rest[call.upperBound...]
        }
        if block.contains("injectAppEnvironment(") {
            for (label, type) in injectionLabels where block.contains("\(label):") {
                injected.insert(type)
            }
        }
        return injected
    }

    /// Each presentation modifier's trailing closure: its kind, 1-based start
    /// line, and brace-matched body.
    private static func presentationBlocks(in src: String) -> [(kind: String, line: Int, body: String)] {
        let chars = Array(src)
        var lineOf = [Int](repeating: 1, count: chars.count + 1)
        var line = 1
        for (i, c) in chars.enumerated() {
            lineOf[i] = line
            if c == "\n" { line += 1 }
        }
        lineOf[chars.count] = line

        func matches(_ needle: [Character], at i: Int) -> Bool {
            guard i + needle.count <= chars.count else { return false }
            for k in 0..<needle.count where chars[i + k] != needle[k] { return false }
            return true
        }

        var blocks: [(String, Int, String)] = []
        var i = 0
        while i < chars.count {
            guard chars[i] == "." else { i += 1; continue }
            guard let kind = presenters.first(where: { matches(Array($0), at: i) }) else { i += 1; continue }

            // Skip the modifier's argument list, then require a trailing closure.
            var p = i + kind.count - 1, depth = 0, closeParen = -1
            while p < chars.count {
                if chars[p] == "(" { depth += 1 }
                if chars[p] == ")" { depth -= 1; if depth == 0 { closeParen = p; break } }
                p += 1
            }
            guard closeParen > 0 else { break }
            var b = closeParen + 1
            while b < chars.count, chars[b] == " " || chars[b] == "\n" { b += 1 }
            guard b < chars.count, chars[b] == "{" else { i = closeParen; continue }

            var e = b
            depth = 0
            while e < chars.count {
                if chars[e] == "{" { depth += 1 }
                if chars[e] == "}" { depth -= 1; if depth == 0 { break } }
                e += 1
            }
            blocks.append((String(kind.dropFirst().dropLast()), lineOf[b], String(chars[b...min(e, chars.count - 1)])))
            i = b + 1
        }
        return blocks
    }
}
