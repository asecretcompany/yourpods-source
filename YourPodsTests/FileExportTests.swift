// YourPodsTests/FileExportTests.swift
import XCTest
import UniformTypeIdentifiers
@testable import YourPods

/// Every export hands its file to `.fileExport(url:)`, which shows the share sheet
/// on iPhone and iPad and a save panel on the Mac.
final class FileExportTests: XCTestCase {
    func test_contentType_perExtension() {
        let rows: [(file: String, expected: UTType)] = [
            ("yourpods_subscriptions.opml", ExportedFile.opml),
            ("yourpods_notes.md", ExportedFile.markdown),
            ("yourpods-export-2026-10-02.json", .json),
            ("unknown.bin", .data),
        ]
        for row in rows {
            let url = URL(fileURLWithPath: "/tmp").appendingPathComponent(row.file)
            XCTAssertEqual(ExportedFile.contentType(for: url), row.expected, row.file)
        }
    }

    func test_fileWrapper_carriesTheWrittenFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileExportTests-\(UUID().uuidString).opml")
        try Data("<opml/>".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let wrapper = try ExportedFile(url: url).fileWrapper()

        XCTAssertEqual(wrapper.regularFileContents, Data("<opml/>".utf8))
    }

    /// The share sheet is iOS-only, so it appears in exactly one place, the modifier's iOS
    /// branch, and the exports all go through the modifier.
    func test_everyExport_goesThroughFileExport() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let app = root.appendingPathComponent("YourPods/YourPods")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 150, "the scan is misrooted")
        func users(of marker: String) throws -> [String] {
            try files.filter { try String(contentsOf: $0, encoding: .utf8).contains(marker) }
                .map { $0.path.replacingOccurrences(of: app.path + "/", with: "") }
                .sorted()
        }
        XCTAssertEqual(try users(of: "ShareSheet(url:"), ["Views/Components/FileExport.swift"])
        XCTAssertEqual(try users(of: ".fileExport(url:"),
                       ["Mac/MacWindowHost.swift", "Views/EpisodeExport/EpisodeExportSheet.swift", "Views/NotesView.swift",
                        "Views/ProfileSelectionView.swift", "Views/SettingsView.swift"])
    }
}
