import XCTest

/// iOS builds the same transcript composition the Mac builds: the saved-transcript store and the publisher indexer,
/// connected to verified downloads and bootstrapped at the root. The App struct cannot be built in a test, so this reads the
/// source the way each platform compiles it.
final class TranscriptAppWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/\(path)"), encoding: .utf8)
    }

    private func appSource() throws -> String { try source("YourPodsApp.swift") }

    /// Drop branches ruled out by a platform test; keep possible branches when a condition is unknown.
    private func compiled(_ source: String, macOS: Bool) -> String {
        func matchesPlatform(_ condition: String) -> Bool? {
            switch condition.trimmingCharacters(in: .whitespaces) {
            case "os(macOS)", "!os(iOS)": macOS
            case "os(iOS)", "!os(macOS)": !macOS
            default: nil
            }
        }
        var kept: [Substring] = []
        var stack: [(matched: Bool, includes: Bool)] = []
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let directive = line.trimmingCharacters(in: .whitespaces)
            if directive.hasPrefix("#if ") {
                let match = matchesPlatform(String(directive.dropFirst(4)))
                stack.append((match == true, match != false))
                continue
            }
            let isElseIf = directive.hasPrefix("#elseif ")
            if isElseIf || directive == "#else" || directive.hasPrefix("#else ") {
                if let branch = stack.popLast() {
                    let match = isElseIf ? matchesPlatform(String(directive.dropFirst(8))) : true
                    stack.append((branch.matched || match == true, !branch.matched && match != false))
                }
                continue
            }
            if directive.hasPrefix("#endif") {
                _ = stack.popLast()
                continue
            }
            if stack.allSatisfy(\.includes) { kept.append(line) }
        }
        return kept.joined(separator: "\n")
    }

    private func iOSCompiled(_ source: String) -> String { compiled(source, macOS: false) }
    private func macCompiled(_ source: String) -> String { compiled(source, macOS: true) }

    func test_theScanner_dropsTheMacBranches_andKeepsTheirElse() {
        let source = "a\n#if os(macOS)\nmac\n#else\nios\n#endif\n#if os(iOS)\nonlyIOS\n#endif\n#if canImport(CarPlay)\ncar\n#endif\nz"
        XCTAssertEqual(iOSCompiled(source), "a\nios\nonlyIOS\ncar\nz")
        XCTAssertEqual(macCompiled(source), "a\nmac\ncar\nz")
    }

    func test_theScanner_evaluatesElseIf_withoutReopeningAnAlreadyTakenBranch() {
        let source = """
        #if os(macOS)
        mac
        #elseif !os(iOS)
        unreachable
        #elseif os(iOS)
        ios
        #else
        other
        #endif
        #if os(macOS)
        mac
        #elseif !os(iOS)
        unreachable
        #else
        ios
        #endif
        """
        XCTAssertEqual(iOSCompiled(source), "ios\nios")
        XCTAssertEqual(macCompiled(source), "mac\nmac")
    }

    func test_iOSBuildsTheSameComposition_andConnectsVerifiedDownloads() throws {
        let source = try appSource()
        let ios = iOSCompiled(source).filter { !$0.isWhitespace }
        for statement in ["lettranscriptComposition=MacTranscriptUIComposition(",
                          "download.onVerifiedDownloadCompleted={[weaktranscriptComposition]completionin",
                          "_macTranscriptComposition=State(initialValue:transcriptComposition)",
                          "_transcriptPresentation=State(initialValue:transcriptComposition)",
                          "transcriptComposition.ultraLookup=ultra.transcriptLookup()",
                          "iflaunchPersistence.allowsLaunchWriters{_=awaitfileAccess.removeStagingFiles(in:directory)}",
                          "return.skipPrivate",
                          ".modifier(IOSTranscriptRootHost(composition:macTranscriptComposition,tools:iosTranscriptTools))"] {
            XCTAssertTrue(ios.contains(statement), statement)
        }
        XCTAssertFalse(ios.contains("TranscriptPresentationContext(resolver:"))
        XCTAssertTrue(ios.contains("if#available(iOS26,macOS26,*){letspeech=MacTranscriptGenerator("))
        XCTAssertEqual(source.filter { !$0.isWhitespace }.components(separatedBy: "MacTranscriptGenerator(").count - 1, 1)
        XCTAssertTrue(ios.contains("progressCoalescer:DevicePlatform.current==.iOS?TranscriptProgressCoalescer(interval:TranscriptProgressCoalescer.iOSInterval):nil"))
    }

    func test_theIOSHost_isAppliedBeforeTheManagersAreInjected() throws {
        let source = try appSource()
        let host = try XCTUnwrap(source.range(of: ".modifier(IOSTranscriptRootHost("))
        let managers = try XCTUnwrap(source.range(of: ".environment(audioManager)"))
        XCTAssertLessThan(host.lowerBound, managers.lowerBound)
    }

    func test_theReader_listsLiveCaptionsOnTheMacOnly_andTheRootSeedsTheTools() throws {
        let reader = try source("Views/Components/TranscriptListSheet.swift")
        let compact = reader.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains(#"#ifos(macOS)Button(String(localized:"captions.title",defaultValue:"LiveCaptions")){transcriptTools.openLiveCaptions()}#endif"#))

        let host = try source("Views/Transcription/IOSTranscriptRootHost.swift")
        XCTAssertTrue(host.contains("@Bindable var tools: IOSTranscriptTools"))
        XCTAssertTrue(host.contains(#".environment(\.transcriptTools, tools)"#))
        XCTAssertTrue(host.contains(".task { await composition.bootstrapIfNeeded() }"))

        let app = try appSource()
        XCTAssertTrue(iOSCompiled(app).contains("@State private var iosTranscriptTools = IOSTranscriptTools()"))
        XCTAssertFalse(macCompiled(app).contains("IOSTranscriptTools"))
        XCTAssertTrue(macCompiled(app).contains(#".environment(\.transcriptTools, macTranscriptTools)"#))
        XCTAssertFalse(iOSCompiled(app).contains(#".environment(\.macUnlockSheetHost,"#))
    }

    func test_bothSaveActionsAndTheirExportersRemainInTheIOSReader() throws {
        let reader = iOSCompiled(try source("Views/Components/TranscriptListSheet.swift")).filter { !$0.isWhitespace }
        for action in [
            #"Button(String(localized:"transcript.save.markdown",defaultValue:"SaveTranscript…")){saveTranscript()}"#,
            #"saveOriginal(url:url,type:episode?.transcriptType,tools:transcriptTools)"#,
            "exportController.availability(for:.markdown)!=.locked",
            "guardtools.isMacUnlockedelse{returnrequestUnlock()}",
            ".background(exportPanel)", ".background(originalSavePanel)",
        ] {
            XCTAssertTrue(reader.contains(action), action)
        }
        XCTAssertEqual(reader.components(separatedBy: ".fileExporter(").count - 1, 2)
    }

    /// The reader shows "Preparing transcription…" and its retry only where a generator is expected.
    func test_theCompositionExpectsAGenerator_onIOS26AndMacOS26OrLater() throws {
        let source = try appSource()
        let ios = iOSCompiled(source).filter { !$0.isWhitespace }
        let mac = macCompiled(source).filter { !$0.isWhitespace }
        let expected = "lettranscriptExpectsGenerator=if#available(iOS26,macOS26,*){true}else{false}"
        for (platform, text) in [("iOS", ios), ("macOS", mac)] {
            XCTAssertEqual(text.components(separatedBy: "lettranscriptExpectsGenerator=").count - 1, 1, "\(platform): one value")
            XCTAssertTrue(text.contains(expected), "\(platform) compiles \(expected)")
            XCTAssertTrue(text.contains("expectsGenerator:transcriptExpectsGenerator,"), "\(platform) hands it to the composition")
        }
        XCTAssertTrue(mac.contains("MacTranscriptGenerator("), "the Mac still builds its generator")
    }
}
