import XCTest

final class MacSpeechAvailabilityGuardTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private static let speechTypes = ["SpeechAnalyzer", "SpeechTranscriber", "AssetInventory", "AnalyzerInput"]

    func test_floorsHold_andEverySpeechUseIsAvailabilityScoped() throws {
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        XCTAssertTrue(project.contains("macOS: \"26.0\""))
        XCTAssertTrue(project.contains("iOS: \"18.0\""))
        let mac = try XCTUnwrap(project.range(of: "  YourPodsMac:\n"))
        let remainder = project[mac.upperBound...]
        let target = String(remainder.components(separatedBy: "\n  YourPodsMenuBarKit:").first ?? "")
        XCTAssertTrue(target.contains("MACOSX_DEPLOYMENT_TARGET: \"26.0\""))
        for name in ["SpeechAnalyzerTranscriptEngine.swift", "MacSpeechInputAdapter.swift", "MacSpeechLocalePolicy.swift",
                     "MacTranscriptGenerator.swift"] {
            let source = try read(name)
            XCTAssertFalse(source.hasPrefix("#if os(macOS)\n"), name)
            XCTAssertEqual(Self.unscoped(Self.speechTypes, marker: "iOS 26, macOS 26", in: source), [], name)
        }
    }

    func test_providerIsGuarded27AndUsesSelectedFormatAndAsyncTrackLoading() throws {
        let source = try read("MacSpeechInputAdapter.swift")
        XCTAssertEqual(Self.unscoped(["AssetInputSequenceProvider"], marker: "iOS 27, macOS 27", in: source), [])
        XCTAssertTrue(source.contains("if #available(iOS 27, macOS 27, *)"))
        XCTAssertTrue(source.contains("@available(iOS 27, macOS 27, *)"))
        XCTAssertTrue(source.contains("AssetInputSequenceProvider(asset:"))
        XCTAssertTrue(source.contains("analyzerFormat:"))
        XCTAssertTrue(source.contains("priority: .background"))
        XCTAssertTrue(source.contains("loadTracks(withMediaType: .audio)"))
        XCTAssertTrue(source.contains("analyzerInputs"))
        XCTAssertFalse(source.contains(".tracks(withMediaType:"))
        XCTAssertFalse(source.contains("AsyncStream"))
        XCTAssertFalse(source.contains("AsyncThrowingStream"))
    }

    func test_engineUsesFinalTimedOptionsAndHonorsSystemResourcesWithoutCaptureOrAuthorization() throws {
        let source = try read("SpeechAnalyzerTranscriptEngine.swift")
        for expected in ["transcriptionOptions: []", "reportingOptions: []", "attributeOptions: [.audioTimeRange]",
                         "priority: .background", "modelRetention: .whileInUse", "prepareToAnalyze(in:",
                         "withProgressReadyHandler:", "bestAvailableAudioFormat(compatibleWith:",
                         "assetInstallationRequest(supporting:", "finalizeAndFinish(through:", "cancelAndFinishNow()"] {
            XCTAssertTrue(source.contains(expected), expected)
        }
        for forbidden in ["ignoresResourceLimits: true", "requestAuthorization", "SFSpeechRecognizer", "CaptureInputSequenceProvider", "AVAudioEngine", "MainActor.assumeIsolated"] {
            XCTAssertFalse(source.contains(forbidden), forbidden)
        }
    }

    func test_providerGuardAcceptsAvailabilityScopesAndRejectsUnguardedUses() {
        let provider = ["AssetInputSequenceProvider"], marker = "iOS 27, macOS 27"
        let rows: [(String, Int, String)] = [
            ("func f() {\nlet p = AssetInputSequenceProvider(asset: a)\n}", 1, "an unguarded use"),
            ("func f() {\nif #available(iOS 27, macOS 27, *) {\nlet p = AssetInputSequenceProvider(asset: a)\n}\n}", 0,
             "a use inside if #available"),
            ("@available(iOS 27, macOS 27, *)\nfunc f() {\nlet p = AssetInputSequenceProvider(asset: a)\n}", 0,
             "a use inside an annotated declaration"),
            ("@available(iOS 27, macOS 27, *)\nfunc f() {\n}\nfunc g() {\nlet p = AssetInputSequenceProvider(asset: a)\n}", 1,
             "an annotation on a closed sibling declaration"),
            ("@available(macOS 27, *)\nfunc f() {\nlet p = AssetInputSequenceProvider(asset: a)\n}", 1,
             "a macOS-only annotation")
        ]
        for (source, expected, reason) in rows {
            XCTAssertEqual(Self.unscoped(provider, marker: marker, in: source).count, expected, reason)
        }
    }

    func test_speechGuardAcceptsAvailabilityScopesAndRejectsUnguardedUses() {
        let marker = "iOS 26, macOS 26"
        let rows: [(String, [Int], String)] = [
            ("@available(iOS 26, macOS 26, *)\nstatic func f(a: Int, analyzer: SpeechAnalyzer,\n b: Int) async {\nlet x = 1\n}", [],
             "a multi-line header naming the type on its first line, under the annotation"),
            ("static func f(a: Int, analyzer: SpeechAnalyzer,\n b: Int) async {\nlet x = 1\n}", [1],
             "the same multi-line header with no annotation"),
            ("@available(iOS 26, macOS 26, *)\nfunc f() {\n}\nfunc g(a: Int, analyzer: SpeechAnalyzer,\n b: Int) {\n}", [4],
             "an annotation whose declaration has closed, above a later multi-line header"),
            ("@available(iOS 27, macOS 27, *)\nfunc f() {\nlet t = SpeechTranscriber(locale: l)\n}", [],
             "a 27 scope satisfies the 26 marker"),
            ("func f() {\nif #available(iOS 26, macOS 26, *) {\nlet t = SpeechTranscriber.isAvailable\n}\n}", [],
             "a use inside if #available"),
            ("@available(macOS 27, *)\nfunc f() {\nlet t = AssetInventory.status\n}", [3],
             "a macOS-only annotation"),
            ("func f() {\nlet e = SpeechAnalyzerTranscriptEngine()\nlet x = analyzerInputs\n}", [],
             "whole identifiers only"),
            ("func f() {\n// SpeechAnalyzer in a comment\nlet i: AnalyzerInput? = nil\n}", [3],
             "comments are ignored, uses are not")
        ]
        for (source, expected, reason) in rows {
            XCTAssertEqual(Self.unscoped(Self.speechTypes, marker: marker, in: source), expected, reason)
        }
    }

    /// Availability follows lexical scopes; an unrelated availability marker cannot bless a use. A use on a
    /// declaration header seen after its `@available` and before its body opens is guarded by that attribute.
    private static func unscoped(_ tokens: [String], marker: String, in source: String) -> [Int] {
        var markers = [marker]
        if marker == "iOS 26, macOS 26" { markers.append("iOS 27, macOS 27") }
        var scopes: [Bool] = [], pendingAvailability = false, violations: [Int] = []
        for (index, raw) in source.components(separatedBy: "\n").enumerated() {
            let line = raw.components(separatedBy: "//").first ?? ""
            if markers.contains(where: { line.contains("@available(\($0), *)") }) { pendingAvailability = true }
            let headerGuarded = pendingAvailability
            let guarded = markers.contains { line.contains("if #available(\($0), *)") }
            for character in line {
                if character == "{" { scopes.append(pendingAvailability || guarded); pendingAvailability = false }
            }
            if tokens.contains(where: { containsIdentifier($0, in: line) }), !headerGuarded, !scopes.contains(true) {
                violations.append(index + 1)
            }
            for character in line where character == "}" { if !scopes.isEmpty { scopes.removeLast() } }
        }
        return violations
    }

    private static func containsIdentifier(_ token: String, in line: String) -> Bool {
        func isIdentifier(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" }
        var searchStart = line.startIndex
        while let range = line.range(of: token, range: searchStart..<line.endIndex) {
            let before = range.lowerBound == line.startIndex ? nil : line[line.index(before: range.lowerBound)]
            let after = range.upperBound == line.endIndex ? nil : line[range.upperBound]
            if !(before.map(isIdentifier) ?? false), !(after.map(isIdentifier) ?? false) { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/Transcription/" + name), encoding: .utf8)
    }
}
