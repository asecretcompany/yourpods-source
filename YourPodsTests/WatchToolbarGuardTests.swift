import XCTest
@testable import YourPods

/// Source scans of the Apple Watch app, which no test target compiles.
///
/// On watchOS 27 the Library screen's `ToolbarItem(placement: .topBarTrailing)` sent SwiftUI into a layout loop that
/// never settled: the clock moved to the center, the list never drew, and watchOS killed the app (0x8BADF00D
/// scene-update watchdog; three device logs from 26.11.0 on watchOS 27.2.1, reproduced on the simulator
/// 2026-11-22, gone with only the toolbar removed). The Library's refresh is now a row in its list.
final class WatchToolbarGuardTests: XCTestCase {

    /// Every Swift file in `YourPodsWatch/`, by name.
    private static func watchSources() throws -> [String: String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPodsWatch")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var sources: [String: String] = [:]
        for case let url as URL in files where url.pathExtension == "swift" {
            sources[url.lastPathComponent] = try String(contentsOf: url, encoding: .utf8)
        }
        return sources
    }

    /// `text` without comments, so a comment that names `.toolbar` can neither trip nor satisfy a scan.
    private static func code(of text: String) -> String {
        text.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") { return nil }
            if let comment = line.range(of: "//") { return String(line[..<comment.lowerBound]) }
            return line
        }.joined(separator: "\n")
    }

    func test_noWatchScreenDeclaresAToolbar() throws {
        let sources = try Self.watchSources()
        XCTAssertFalse(sources.isEmpty, "the scan found no Watch sources: the path is wrong, so the guard would pass vacuously")
        // Toolbar items, not every `.toolbar…` modifier: `.toolbarBackground` or `.toolbar(.hidden, for:)` add no item.
        let offenders = sources.filter {
            let code = Self.code(of: $0.value)
            return code.contains(".toolbar {") || code.contains(".toolbar(content:") || code.contains("ToolbarItem")
        }.keys.sorted()
        XCTAssertEqual(offenders, [],
                       "a toolbar item froze the Watch Library on watchOS 27. Put controls in the screen's list, or prove "
                       + "the toolbar on a watchOS 27 device first and relax this guard deliberately")
    }

    func test_libraryOffersSyncWithIPhone_asARowThatAsksTheIPhoneAgain() throws {
        let library = Self.code(of: try XCTUnwrap(try Self.watchSources()["WatchLibraryView.swift"]))
        let squeezed = library.components(separatedBy: .whitespacesAndNewlines).joined()
        XCTAssertTrue(squeezed.contains("WatchLibrarySyncRow(loadState:sessionManager.libraryLoadState,isPhoneReachable:sessionManager.isPhoneReachable)"),
                      "the Library's sync row must show the shared row state from the live load state and reachability")
        let syncRow = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "syncRow", in: library),
                                    "the Library needs its syncRow")
        XCTAssertTrue(syncRow.contains("sessionManager.requestLibrary()"), "tapping the row asks the iPhone again")
        XCTAssertTrue(syncRow.contains(".disabled(!row.isTappable)"),
                      "the row can't be tapped while syncing or with the iPhone out of reach")
        for animated in ["ProgressView", "symbolEffect", ".animation("] {
            XCTAssertFalse(syncRow.contains(animated),
                           "\(animated): nothing animates in the row that replaced the toolbar control that froze Library")
        }
    }
}
