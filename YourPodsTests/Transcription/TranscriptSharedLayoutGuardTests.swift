import XCTest

final class TranscriptSharedLayoutGuardTests: XCTestCase {
    static let services = ["DownloadedPublisherTranscriptIndexer", "MacTranscriptServices", "MacTranscriptToolsAdapter",
        "MacTranscriptUIComposition", "TranscriptLibrarySearch", "TranscriptLibraryStore", "TranscriptLocalFileStore",
        "TranscriptSearchPlaybackRouter", "TranscriptSearchWindowModel"]
    static let speech = ["LocalEpisodeAudioProviding", "MacSpeechInputAdapter", "MacSpeechLocalePolicy", "MacTranscriptGenerator",
        "SpeechAnalyzerTranscriptEngine"]
    static let views = ["TranscriptLibrarySearchView", "TranscriptionSettingsView"]
    static let stillMacOnly: Set<String> = []

    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func test_sharedTranscriptFiles_liveOutsideMac_withNoFileWideMacGuard() throws {
        for (folder, names) in [("Services/Transcription", Self.services + Self.speech),
                               ("Views/Transcription", Self.views)] {
            for name in names {
                let source = try read("YourPods/YourPods/\(folder)/\(name).swift")
                XCTAssertEqual(Self.hasFileWideMacGuard(source), Self.stillMacOnly.contains(name), name)
                XCTAssertFalse(exists("YourPods/YourPods/Mac/Transcription/\(name).swift"), "\(name) still in Mac/")
            }
        }
    }

    func test_macTranscriptionFolder_holdsOnlyWhatHasNotMovedYet() throws {
        XCTAssertEqual(try swiftFiles(in: "YourPods/YourPods/Mac/Transcription"),
            ["LiveCaptionsProjection.swift", "LiveCaptionsWindow.swift"])
    }

    func test_theSettingsView_isItsOwnFile_andTheCompositionFileHoldsNoView() throws {
        XCTAssertTrue(try read("YourPods/YourPods/Views/Transcription/TranscriptionSettingsView.swift").contains("struct TranscriptionSettingsView: View"))
        XCTAssertFalse(try read("YourPods/YourPods/Services/Transcription/MacTranscriptUIComposition.swift").contains(": View"))
    }

    func test_fileWideMacGuardDetection_table() {
        let rows: [(String, Bool)] = [
            ("#if os(macOS)\nimport SwiftUI\n#endif\n", true),
            ("#if os(macOS)\r\nimport SwiftUI\r\n#endif\r\n", true),
            ("\n// A file comment.\n\n#if os(macOS)\nimport SwiftUI\n#endif\n", true),
            ("import SwiftUI\n\n#if os(macOS)\nstruct V {}\n#endif\n", true),
            ("import SwiftUI\n\nstruct V {}\n#if os(macOS)\nextension V {}\n#endif\n", false),
            ("import SwiftUI\n\n#if os(iOS)\nstruct V {}\n#endif\n", false),
        ]
        for (source, expected) in rows {
            XCTAssertEqual(Self.hasFileWideMacGuard(source), expected, source.debugDescription)
        }
    }

    // MARK: - Helpers

    /// A Mac-only file: its first line that is not blank, a `//` comment or an `import` opens `#if os(macOS)`.
    static func hasFileWideMacGuard(_ source: String) -> Bool {
        let first = source.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("//") && !$0.hasPrefix("import ") }
        return first?.hasPrefix("#if os(macOS)") ?? false
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
    }

    private func swiftFiles(in path: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(path).path)
            .filter { $0.hasSuffix(".swift") }
            .sorted()
    }
}
