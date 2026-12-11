// YourPodsTests/SettingsPaneTests.swift
import XCTest
@testable import YourPods

final class SettingsPaneTests: XCTestCase {
    func test_allShowsEverySection_andEachTabShowsOnlyItsOwn() {
        let sections: [SettingsPane] = [.general, .playback, .translation, .syncAndAccount, .notifications, .advanced]
        for section in sections {
            XCTAssertTrue(SettingsPane.all.shows(section), "iOS shows \(section)")
            for tab in SettingsPane.macTabs {
                XCTAssertEqual(tab.shows(section), tab == section, "\(tab) showing \(section)")
            }
        }
        XCTAssertFalse(SettingsPane.all.shows(.menuBar), "iOS never includes Menu Bar")
        XCTAssertFalse(SettingsPane.all.shows(.transcription), "iOS keeps local transcription out of shared Settings")
        XCTAssertTrue(SettingsPane.menuBar.shows(.menuBar))
        XCTAssertFalse(SettingsPane.menuBar.shows(.transcription))
        XCTAssertTrue(SettingsPane.transcription.shows(.transcription))
        XCTAssertFalse(SettingsPane.transcription.shows(.menuBar))
    }

    // MARK: - iPhone and iPad categories (grouped like the Mac, not one long scroll)

    func test_phoneCategories_areTheMacTabsPlusWatchAndCarPlay_inOrder() {
        XCTAssertEqual(SettingsPane.phoneCategories.map(\.rawValue),
                       ["general", "playback", "translation", "transcription", "syncAndAccount", "notifications", "ultra", "devices", "advanced"])
        XCTAssertFalse(SettingsPane.macTabs.contains(.devices), "the Mac has no Watch or CarPlay settings")
        XCTAssertFalse(SettingsPane.macTabs.contains(.about), "the Mac keeps About in General")
        XCTAssertFalse(SettingsPane.phoneCategories.contains(.localAgentAccess), "Local Agent Access is Mac-only")
        XCTAssertFalse(SettingsPane.visiblePhoneCategories(ultraEnabled: true).contains(.localAgentAccess),
                       "the iPhone and iPad Settings home never routes to Local Agent Access")
    }

    /// About is its own row on iPhone and iPad, and part of General in the Mac window.
    func test_about_isItsOwnPaneOnThePhone_andInGeneralOnTheMac() {
        let cases: [(pane: SettingsPane, onMac: Bool, shows: Bool)] = [
            (.about, false, true),
            (.general, false, false),
            (.general, true, true),
            (.all, false, true),
            (.playback, false, false),
            (.playback, true, false),
        ]
        for c in cases {
            XCTAssertEqual(c.pane.shows(.about, onMac: c.onMac), c.shows, "\(c.pane) onMac=\(c.onMac)")
        }
    }

    func test_devices_showsOnlyInItsOwnPane_andInAll() {
        for pane in SettingsPane.allCases {
            XCTAssertEqual(pane.shows(.devices, onMac: false), pane == .devices || pane == .all, "\(pane)")
        }
        XCTAssertFalse(SettingsPane.devices.shows(.general, onMac: false))
    }

    func test_macTabs_keepDedicatedMenuBarAgentAndTranscriptionRoutes() throws {
        XCTAssertEqual(SettingsPane.macTabs.map(\.rawValue), [
            "general", "playback", "translation", "menuBar", "localAgentAccess", "syncAndAccount", "notifications", "ultra", "advanced", "transcription"
        ])
        XCTAssertFalse(SettingsPane.visibleMacTabs(transcriptProviderAvailable: false, ultraEnabled: false).contains(.transcription))
        XCTAssertTrue(SettingsPane.visibleMacTabs(transcriptProviderAvailable: true, ultraEnabled: false).contains(.transcription))

        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let mac = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacSettingsWindow.swift"), encoding: .utf8)

        // Keep Mac-only routes concrete: the agent pane has its own owner, Menu Bar owns its
        // Settings-window unlock callback, and Transcription uses the Mac provider composition.
        XCTAssertTrue(mac.contains("visibleMacTabs(transcriptProviderAvailable: transcriptPresentation?.episodeResolver != nil, ultraEnabled: ultraStore?.isEnabled == true)"))
        XCTAssertTrue(mac.contains("if pane == .localAgentAccess {"))
        XCTAssertTrue(mac.contains("MacAgentAccessSettings()"), "the Mac-only route owns its dedicated Local Agent Access view")
        XCTAssertTrue(mac.contains("if pane == .menuBar {"))
        XCTAssertTrue(mac.contains("MenuBarSettingsView(requestMacUnlock: macUnlockPresenter.requestCallback(for: .settingsWindow))"))
        XCTAssertTrue(mac.contains("if pane == .transcription {"))
        XCTAssertTrue(mac.contains("if let composition = transcriptPresentation as? MacTranscriptUIComposition"))
        XCTAssertTrue(mac.contains("TranscriptionSettingsView(composition: composition)"),
                      "transcription is free (2026-10-16): its pane has no unlock callback")
    }

    func test_theSettingsHome_routesTranscriptionToItsOwnView_andThePaneSaysWhyAGeneratorIsMissing() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views")
        let home = try String(contentsOf: views.appendingPathComponent("Settings/SettingsHomeView.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains("pane == .transcription"))
        XCTAssertTrue(home.contains("as? MacTranscriptUIComposition"))
        XCTAssertNotNil(home.range(
            of: #"TranscriptionSettingsView\(composition: composition\)\s*\.navigationTitle\(pane.title\)\s*\.miniPlayerScrollInset\(\)"#,
            options: .regularExpression))
        XCTAssertTrue(home.contains(#"ProgressView(String(localized: "transcription.preparing""#))
        XCTAssertTrue(home.contains("SettingsView(pane: pane, embedsNavigationStack: false)"))

        let settings = try String(contentsOf: views.appendingPathComponent("Transcription/TranscriptionSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("else if composition.isBootstrapped, !composition.expectsGenerator,"),
                      "only a successful store-only bootstrap should say the OS is too old")
        XCTAssertTrue(settings.contains("TranscriptDeviceCopy.requiresNewerOS("))
        XCTAssertTrue(settings.contains(".disabled(generator == nil)"))
        XCTAssertTrue(settings.contains(".accessibilityLabel(TranscriptDeviceCopy.preferGenerated(device))"))
        XCTAssertTrue(settings.contains(".accessibilityHint(TranscriptDeviceCopy.preferGeneratedHint(device))"))
    }

    // MARK: - The YourPods Ultra pane (parity C8): a pane only while the store's flag is on

    func test_ultra_isAPaneOnlyWhileUltraIsOn() {
        let old: [SettingsPane] = [.general, .playback, .translation, .transcription, .syncAndAccount, .notifications, .devices, .advanced]
        XCTAssertEqual(SettingsPane.visiblePhoneCategories(ultraEnabled: false), old, "only the Ultra row is hidden")
        XCTAssertEqual(SettingsPane.visiblePhoneCategories(ultraEnabled: true),
                       [.general, .playback, .translation, .transcription, .syncAndAccount, .notifications, .ultra, .devices, .advanced])
        XCTAssertFalse(SettingsPane.visibleMacTabs(transcriptProviderAvailable: true, ultraEnabled: false).contains(.ultra))
        XCTAssertEqual(SettingsPane.visibleMacTabs(transcriptProviderAvailable: true, ultraEnabled: true).map(\.rawValue),
                       ["general", "playback", "translation", "menuBar", "localAgentAccess", "syncAndAccount", "notifications", "ultra", "advanced", "transcription"])
        XCTAssertFalse(SettingsPane.visibleMacTabs(transcriptProviderAvailable: false, ultraEnabled: true).contains(.transcription),
                       "the two filters are independent")
        XCTAssertTrue(SettingsPane.ultra.shows(.ultra))
        XCTAssertTrue(SettingsPane.all.shows(.ultra))
        XCTAssertFalse(SettingsPane.playback.shows(.ultra))
        XCTAssertFalse(SettingsPane.ultra.shows(.playback), "the pane holds only its own sections")
        XCTAssertEqual(SettingsPane.ultra.title, "YourPods Ultra")
        XCTAssertEqual(SettingsPane.ultra.systemImage, "sparkles")
    }

    /// `phoneCategories` now holds `.ultra`, so a home that iterated it would draw an empty "YourPods Ultra" row for every account.
    func test_bothSettingsHomes_listTheUltraPaneOnlyThroughTheFlag() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let home = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Settings/SettingsHomeView.swift"), encoding: .utf8)
        XCTAssertTrue(home.contains("ForEach(SettingsPane.visiblePhoneCategories(ultraEnabled: ultraStore?.isEnabled == true))"))
        XCTAssertFalse(home.contains("ForEach(SettingsPane.phoneCategories)"))
        let mac = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacSettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(mac.contains(".onChange(of: ultraStore?.isEnabled)"), "the window leaves the pane when the flag turns off")
        XCTAssertTrue(mac.contains("if enabled != true, selection == .ultra { selection = .general }"), "and goes to General, only from the Ultra tab")
    }

    /// A pushed Ultra pane on iPhone and iPad pops when the flag turns off, so no screen titled "YourPods Ultra" outlives it (C10).
    /// iOS only: `dismiss()` in the Mac's Settings window would close the window, and the Mac tab resets its selection instead.
    func test_aPushedUltraPane_popsWhenTheFlagTurnsOff_onIOSOnly() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift"), encoding: .utf8)
        let onChange = ".onChange(of: ultraStore?.isEnabled) { _, enabled in if enabled != true, pane == .ultra { dismiss() } }"
        let navigation = "@Environment(NavigationState.self) private var navigationState"
        XCTAssertEqual(source.components(separatedBy: onChange).count - 1, 1, "the pop is written once")
        // The pop is the only line between its own `#if os(iOS)` and `#endif`.
        let lines = source.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let at = try XCTUnwrap(lines.firstIndex(of: onChange))
        XCTAssertEqual(lines[at - 1], "#if os(iOS)")
        XCTAssertEqual(lines[at + 1], "#endif")
        // `dismiss` is read next to the iOS-only navigation state, inside the same `#if os(iOS)` block.
        let navigationAt = try XCTUnwrap(source.range(of: navigation)).upperBound
        let tail = String(source[navigationAt...].prefix(400))
        let dismissAt = try XCTUnwrap(tail.range(of: "@Environment(\\.dismiss) private var dismiss"), "SettingsView reads dismiss beside the navigation state")
        XCTAssertFalse(tail[..<dismissAt.lowerBound].contains("#endif"), "and before the block closes")
    }

    /// A `Section` added to the settings `Form` without a `pane.shows` gate would appear on all five Mac
    /// tabs, and the iOS tests can't see it. Walks the brace depth of `Form { ... }` and fails any line
    /// directly inside it that is not a gate, a closing brace or a preprocessor line.
    func test_settingsForm_gatesEveryDirectChild() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift"), encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        let formIndex = try XCTUnwrap(lines.firstIndex { $0.contains("Form {") }, "SettingsView has a Form")

        var depth = 0
        var gates = 0
        for (index, line) in lines.enumerated().dropFirst(formIndex) {
            let code = Self.codeOnly(line).trimmingCharacters(in: .whitespaces)
            if index > formIndex, depth == 1, !code.isEmpty {
                if code.hasPrefix("if pane.shows(") {
                    gates += 1
                } else {
                    let allowed = code == "}" || ["#if", "#else", "#elseif", "#endif"].contains { code.hasPrefix($0) }
                    XCTAssertTrue(allowed, "SettingsView.swift:\(index + 1) sits directly inside Form without a pane.shows gate: \(line)")
                }
            }
            depth += code.filter { $0 == "{" }.count - code.filter { $0 == "}" }.count
            if depth <= 0 { break }
        }
        XCTAssertGreaterThanOrEqual(gates, 10, "the walk saw the gates (a broken walk must not pass for want of lines)")
    }

    /// A line with its string literals and `//` comment removed, so a brace inside either is not counted.
    private static func codeOnly(_ line: String) -> String {
        var out = ""
        var inString = false
        var escaped = false
        var previous: Character?
        for character in line {
            if inString {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
            } else if character == "\"" {
                inString = true
            } else if character == "/", previous == "/" {
                out.removeLast()
                break
            } else {
                out.append(character)
            }
            previous = character
        }
        return out
    }

    /// Shared panes keep their gated sections in SettingsView; Menu Bar, Local Agent Access and
    /// Transcription route through their dedicated owners in MacSettingsWindow.
    func test_settingsView_gatesSectionsForEveryTab() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift"), encoding: .utf8)
        for pane in SettingsPane.macTabs where pane != .menuBar && pane != .localAgentAccess && pane != .transcription {
            XCTAssertTrue(source.contains("if pane.shows(.\(pane.rawValue)) {"), "a section is gated for \(pane)")
        }
        XCTAssertTrue(source.contains("if pane.shows(.ultra) {"), "the Ultra pane's sections are gated")
        let sharedSections: [SettingsPane] = [.general, .playback, .syncAndAccount, .notifications, .advanced]
        for section in sharedSections {
            XCTAssertTrue(source.contains("if pane.shows(.\(section.rawValue)) {"), "shared SettingsView keeps its \(section) section")
        }
        let mac = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacSettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(mac.contains("if pane == .menuBar {"))
        XCTAssertTrue(mac.contains("MenuBarSettingsView(requestMacUnlock:"))
        XCTAssertTrue(mac.contains("if pane == .localAgentAccess {"))
        XCTAssertTrue(mac.contains("MacAgentAccessSettings()"))
        XCTAssertTrue(mac.contains("if pane == .transcription {"))
        XCTAssertTrue(mac.contains("TranscriptionSettingsView("))
        XCTAssertFalse(source.contains("MenuBarSettingsView"), "shared iOS sheets never read Mac-only owners")
        XCTAssertFalse(source.contains("MacAgentAccessSettings"), "shared iOS Settings never routes the Mac-only agent pane")
        XCTAssertFalse(source.contains("TranscriptionSettingsView"), "Transcription routes outside the shared Settings form")
        XCTAssertTrue(source.contains("init(pane: SettingsPane = .all)"), "iOS keeps calling SettingsView()")
    }

    // MARK: - Back from a pushed screen

    /// Every screen Settings pushes on the Mac brings its own Back bar. The Settings window's
    /// toolbar belongs to its tabs, and the back button SwiftUI put there drew off-centre in a box
    /// and never went back. The bar pops with `dismiss()` instead.
    func test_everyMacSettingsPush_bringsItsOwnBackBar() throws {
        let files = try SourceScanning.swiftSources(under: ["YourPods/YourPods/Views"])
        var pushes = 0
        var missing: [String] = []
        for path in ["YourPods/YourPods/Views/SettingsView.swift", "YourPods/YourPods/Views/AboutSyncView.swift"] {
            let source = try XCTUnwrap(files.first { $0.path == path }?.text, path)
            let text = SourceScanning.prepared(source)
            for index in SourceScanning.indices(of: "NavigationLink", in: text) {
                let open = SourceScanning.skipSpaces(text, index + "NavigationLink".count)
                guard open < text.count, text[open] == "{",
                      let close = SourceScanning.matching(text, open: open) else { continue }
                pushes += 1
                if !String(text[open...close]).contains(".settingsBackBar()") {
                    missing.append("\(path):\(SourceScanning.line(of: index, in: text))")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(pushes, 9, "the scan found the Mac's Settings pushes")
        XCTAssertEqual(missing, [], "a Settings push without its Back bar")
    }
}
