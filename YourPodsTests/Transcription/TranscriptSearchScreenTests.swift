import XCTest
import SwiftUI
@testable import YourPods

/// Transcript Search on iPhone and iPad: the Mac's search view, its layout choice and the two ways to open it.
final class TranscriptSearchScreenTests: XCTestCase {
    func test_theView_readsUnlockedFromTheTools_andKeepsMacChromeOnTheMac() throws {
        let view = try read("YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift")
        XCTAssertFalse(view.hasPrefix("#if os(macOS)")); XCTAssertFalse(view.contains("MacFeatureGate"))
        XCTAssertTrue(view.contains("transcriptTools?.isMacUnlocked ?? false")); XCTAssertTrue(view.contains("transcriptTools?.macUnlockRevision ?? 0"))
        for macOnly in ["HSplitView", ".frame(minWidth: 800, minHeight: 520)"] {
            let at = try XCTUnwrap(view.range(of: macOnly))
            XCTAssertTrue(view[..<at.lowerBound].suffix(400).contains("#if os(macOS)"), macOnly)
        }
        for forbidden in ["fetchTranscript(", ".generate(", "downloadManager.download(", "playEpisode(", "AVPlayer("] {
            XCTAssertFalse(view.contains(forbidden), "opening search never fetches, downloads, generates or plays on its own: \(forbidden)")
        }
    }

    func test_layout_table() {
        let rows: [(UserInterfaceSizeClass?, TranscriptSearchLayout)] = [(.regular, .sideBySide), (.compact, .stack), (nil, .stack)]
        for (sizeClass, expected) in rows {
            XCTAssertEqual(TranscriptSearchLayout.mode(horizontalSizeClass: sizeClass), expected, "\(String(describing: sizeClass))")
        }
    }

    func test_bothEntryPoints_reachTheSearchSheet() throws {
        let library = try read("YourPods/YourPods/Views/LibraryView.swift")
        XCTAssertTrue(library.contains("transcriptTools.openTranscriptSearch()"), "the Library menu opens Transcript Search")

        let host = try read("YourPods/YourPods/Views/Transcription/IOSTranscriptRootHost.swift")
        let sheet = try XCTUnwrap(host.range(of: ".sheet(isPresented: $tools.isSearchPresented)"))
        let tools = try XCTUnwrap(host.range(of: ".environment(\\.transcriptTools, tools)"))
        XCTAssertLessThan(sheet.lowerBound, tools.lowerBound, "the root sheet sits inside the tools environment, so it inherits them")

        let reader = try read("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(reader.contains("showsTranscriptSearch = true"), "on iOS the reader presents search from its own sheet")
        XCTAssertTrue(reader.contains("TranscriptSearchSheet()"))
        XCTAssertTrue(reader.contains("transcriptTools.openTranscriptSearch()"), "the Mac reader still opens the search window")
    }

    /// VoiceOver: the Library's "Transcript Search" item acts like the reader's Tools-menu item of the same name, so it carries the same
    /// hint (what the search covers, and that it needs two characters), not none.
    func test_theLibraryMenuItem_carriesTheSameHintAsTheReadersToolsMenu() throws {
        let library = try read("YourPods/YourPods/Views/LibraryView.swift")
        let item = try XCTUnwrap(library.range(of: "transcriptTools.openTranscriptSearch()"))
        let following = String(library[item.upperBound...].prefix(500))
        XCTAssertTrue(following.contains(".accessibilityHint(TranscriptDeviceCopy.searchQueryHint(.current))"),
                      "the Library menu item has a hint")
        let reader = try read("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(reader.contains(".accessibilityHint(TranscriptDeviceCopy.searchQueryHint(.current))"), "the reader's item keeps its hint")
    }

    /// The export controls ask for availability while SwiftUI evaluates a body. A `Binding` kept in the export context's closure
    /// answers there with the value it was made with: on the iPad simulator the query read `""` in every such read while the
    /// model held "bell rang", so the record gate never matched and every format was disabled. A source check, because only a
    /// hosted full view reproduces a read during a view update; the simulator run is the behavioural proof.
    func test_theExportContext_gatesTheRecordOnTheQueryAsTyped_notOnABindingCapturedWithTheController() throws {
        let view = try read("YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift")
        let start = try XCTUnwrap(view.range(of: "private func makeExportController("))
        let end = try XCTUnwrap(view.range(of: "private func makeModel(", range: start.upperBound..<view.endIndex))
        let make = String(view[start.upperBound..<end.lowerBound]).filter { !$0.isWhitespace }
        XCTAssertFalse(make.contains("=$query"), "the controller keeps no binding to the query: \(make)")
        let gateStart = try XCTUnwrap(make.range(of: "letrecord="), make)
        let gateEnd = try XCTUnwrap(make.range(of: ":nil", range: gateStart.upperBound..<make.endIndex), make)
        let gate = String(make[gateStart.upperBound..<gateEnd.upperBound])
        XCTAssertTrue(gate.contains("model?.query==exportInputs.query"), "the gate compares against the live typed query: \(gate)")
        XCTAssertFalse(gate.contains(".wrappedValue"), "the record gate reads no stored binding: \(gate)")
        let body = view.filter { !$0.isWhitespace }
        XCTAssertTrue(body.contains(".onChange(of:query){_,typedinexportInputs.query=typedexportController?.invalidate()"),
                      "the query change updates the holder before invalidating export")
    }

    func test_theExportContext_readsLiveVisibilityLocaleAndWindowRevision_notCapturedBindings() throws {
        let view = try read("YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift")
        let start = try XCTUnwrap(view.range(of: "private func makeExportController("))
        let end = try XCTUnwrap(view.range(of: "private func makeModel(", range: start.upperBound..<view.endIndex))
        let make = String(view[start.upperBound..<end.lowerBound]).filter { !$0.isWhitespace }
        for input in ["$isVisible", "$localeRevision", "$exportWindowRevision", ".wrappedValue"] {
            XCTAssertFalse(make.contains(input), "\(input) can be stale during a body-time availability read")
        }
        for fence in ["isVisible:exportInputs.isVisible", "localeRevision:exportInputs.localeRevision",
                      "ownership.windowRevision=exportInputs.windowRevision", "model?.context==live",
                      "model?.isLoading==false", "isVisible:live.isVisible", "isUnlocked:live.isUnlocked"] {
            XCTAssertTrue(make.contains(fence), "preserve export fence: \(fence)")
        }
        let body = view.filter { !$0.isWhitespace }
        for update in [".onAppear{exportInputs.windowRevision&+=1exportInputs.isVisible=true",
                       ".onDisappear{exportInputs.isVisible=falseexportInputs.windowRevision&+=1",
                       ".receive(on:DispatchQueue.main)){_inlocaleRevision&+=1exportInputs.localeRevision=localeRevision"] {
            XCTAssertTrue(body.contains(update), "keep the export inputs current: \(update)")
        }
    }

    // MARK: - Helpers

    private func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
