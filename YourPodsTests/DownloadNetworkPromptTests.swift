import XCTest
@testable import YourPods

/// The cellular question for tapped downloads.
@MainActor
final class DownloadNetworkPromptTests: XCTestCase {

    private static let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("YourPods/YourPods")

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.appRoot.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments blanked, string literals kept: these files' doc comments name the very modifiers pinned here.
    private func code(_ path: String) throws -> String {
        String(SourceScanning.masked(try source(path), keepStrings: true))
    }

    func test_route_asksOnlyOnCellularWithWiFiOnly() {
        XCTAssertEqual(DownloadNetworkPrompt.route(policy: .wifiOnly, isExpensive: true, isConnected: true, platform: .iOS), .ask)
        XCTAssertEqual(DownloadNetworkPrompt.route(policy: .wifiOnly, isExpensive: false, isConnected: true, platform: .iOS),
                       .start(cellularAllowed: true))
        XCTAssertEqual(DownloadNetworkPrompt.route(policy: .wifiOnly, isExpensive: true, isConnected: true, platform: .macOS),
                       .start(cellularAllowed: true))
    }

    /// Each answer reaches the manager as the session it names. Swapped, Wait for Wi-Fi would spend cellular data.
    func test_theDialogsAnswers_startOnTheSessionEachNames() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dm-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeDownloadTransport()
        let dm = DownloadManager(downloadsDirectory: dir, transport: fake)
        try await dm.waitUntilReady()
        await dm.waitForSettledOperations()

        func pending(_ guid: String) -> DownloadNetworkPrompt.Pending {
            .init(request: DownloadRequest(queueItem: QueueItem(id: guid, title: guid, podcastTitle: "P",
                                                                audioUrl: "https://m.example/\(guid).mp3", artworkUrl: nil,
                                                                durationSeconds: nil, podcastUrl: "", pubDate: nil)),
                  manager: dm)
        }
        DownloadNetworkPrompt.answer(.downloadNow, to: pending("now"))
        DownloadNetworkPrompt.answer(.waitForWiFi, to: pending("wait"))
        await dm.waitForSettledOperations()

        XCTAssertEqual(try fake.lastStart(of: "now").session, .anyNetwork)
        XCTAssertEqual(dm.record(for: "now")?.cellularAllowed, true)
        XCTAssertEqual(try fake.lastStart(of: "wait").session, .wifiOnly)
        XCTAssertEqual(dm.record(for: "wait")?.cellularAllowed, false)

        // And the buttons are wired to the answer their label names.
        let prompt = try code("Views/Components/DownloadNetworkPrompt.swift")
        XCTAssertTrue(prompt.contains(#"Button("Download Now") { Self.answer(.downloadNow, to: pending) }"#))
        XCTAssertTrue(prompt.contains(#"Button("Wait for Wi-Fi") { Self.answer(.waitForWiFi, to: pending) }"#))

        await dm.waitForRecordWrites()
        await dm.waitForSettledOperations()
    }

    func test_prompt_isInstalledAtEveryPresentationRoot() throws {
        // A sheet needs its own: a question presented from the view behind a sheet never appears.
        let content = try code("Views/ContentView.swift")
        XCTAssertEqual(SourceScanning.indices(of: ".downloadNetworkPrompt()", in: Array(content)).count, 2,
                       "ContentView has two roots: the main window and the hidden-destination sheet")
        // On the hidden-destination sheet the modifier goes BEFORE the .environment(…) chain: it reads
        // SettingsManager from above itself, and a Mac sheet inherits nothing.
        let sheet = try XCTUnwrap(content.range(of: "modalDestinationContent(for: destination)"))
        let tail = content[sheet.upperBound...]
        let prompt = try XCTUnwrap(tail.range(of: ".downloadNetworkPrompt()"))
        let injection = try XCTUnwrap(tail.range(of: ".environment(settingsManager)"))
        XCTAssertLessThan(prompt.lowerBound, injection.lowerBound,
                          "the hidden-destination sheet must install the prompt before it injects the environment")
        for path in ["Views/EpisodeDetailSheet.swift", "Views/PodcastSearchView.swift", "Views/SharedEpisodePreviewSheet.swift"] {
            XCTAssertEqual(SourceScanning.indices(of: ".downloadNetworkPrompt()", in: Array(try code(path))).count, 1,
                           "\(path) must install the cellular question on its sheet")
        }
    }

    func test_playerUpNextSheet_installsItsOwnPrompt() throws {
        // The full player is a cover over ContentView, and its Up Next sheet is a second layer on top. QueueView
        // offers Download on a queue row, so a question raised by ContentView's prompt would open two layers
        // behind it and never appear. The sheet needs its own, applied to QueueView from outside.
        let content = try code("Views/PlayerView.swift")
        let queue = try XCTUnwrap(content.range(of: "QueueView()"), "PlayerView presents QueueView in a sheet")
        let tail = content[queue.upperBound...]
        let prompt = try XCTUnwrap(tail.range(of: ".downloadNetworkPrompt()"), "the Up Next sheet must install the prompt")
        let injection = try XCTUnwrap(tail.range(of: ".environment(playerManager)"))
        XCTAssertLessThan(prompt.lowerBound, injection.lowerBound, "before the sheet's .environment(…) chain, like ContentView's")
        XCTAssertEqual(SourceScanning.indices(of: ".downloadNetworkPrompt()", in: Array(content)).count, 1)
    }

    func test_episodeDetailSheet_readsRequestDownloadInAChildOfItsPrompt() throws {
        // An @Environment read sees the environment ABOVE the view that declares it. EpisodeDetailSheet
        // installs the prompt in its own body, so the Download tile has to read requestDownload from a child,
        // or it receives the presenter's action and the question opens behind the sheet. (The sheet struct
        // keeps its own read for the transcript Download button, which only the Mac shows.)
        let chars = Array(try code("Views/EpisodeDetailSheet.swift"))
        let child = try XCTUnwrap(SourceScanning.indices(of: "struct DownloadActionButton", in: chars).first)
        let open = try XCTUnwrap(chars[child...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(chars, open: open))
        let reads = SourceScanning.indices(of: #"@Environment(\.requestDownload)"#, in: chars)
        XCTAssertTrue(reads.contains { (open..<close).contains($0) }, "DownloadActionButton must read requestDownload itself")
        let tile = SourceScanning.indices(of: #"isDownloaded ? "Downloaded" : "Download""#, in: chars)
        XCTAssertEqual(tile.count, 1, "the Download tile exists once")
        XCTAssertTrue(tile.allSatisfy { (open..<close).contains($0) }, "and it is the child's, not a tile in the sheet body")
    }

    func test_downloadNetworkPicker_isIPhoneAndIPadOnly() throws {
        let settings = try source("Views/SettingsView.swift")
        XCTAssertEqual(IOSOnlyRegions.isIOSOnly(#"Picker("Download Network""#, in: settings), true,
                       "the Download Network picker sits inside #if os(iOS): the Mac never waits for Wi-Fi")
    }
}
