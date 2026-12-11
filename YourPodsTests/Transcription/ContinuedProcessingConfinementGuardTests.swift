import XCTest

final class ContinuedProcessingConfinementGuardTests: XCTestCase {
    private let app = "YourPods/YourPods/"
    private var scheduler: String { app + "Services/Transcription/ContinuedProcessingScheduler.swift" }
    // SourceScanning takes a file one directory under the root; this guard is nested.
    private let rootAnchor = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("SourceScanning.swift").path

    func test_backgroundTasks26_isNamedInOneFile() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods"], testFile: rootAnchor)
        XCTAssertEqual(sources.filter { $0.text.contains("BGContinuedProcessingTask") }.map(\.path), [scheduler])
    }

    func test_theScheduler_registersOnceBeforeSubmitting_refusesFast_andAlwaysCompletes() throws {
        let source = try read(scheduler)
        let registration = "register(forTaskWithIdentifier:"
        XCTAssertEqual(source.components(separatedBy: registration).count - 1, 1)
        if let register = source.range(of: registration),
           let submit = source.range(of: "BGTaskScheduler.shared.submit") {
            XCTAssertLessThan(register.lowerBound, submit.lowerBound)
        } else {
            XCTFail("Missing registration or submission")
        }
        for required in [
            #"static let identifierPrefix = "com.asecretcompany.yourpods.transcribe.""#,
            "Self.identifierPrefix + UUID().uuidString", "registered.insert(identifier).inserted",
            "request.strategy = .fail", "setTaskCompleted(success:", "expirationHandler",
            "performOnMainActor", "using: .main", "handle.attach(task)",
            "if #available(iOS 27, *)", "try await BGTaskScheduler.shared.submitTaskRequest(",
            "try BGTaskScheduler.shared.submit(",
        ] {
            XCTAssertTrue(source.contains(required), "Missing \(required)")
        }
        XCTAssertFalse(source.contains("MainActor.assumeIsolated"))
    }

    func test_theWildcardIdentifier_isPermitted_andTheAppWiresTheRunner() throws {
        for path in ["project.yml", "YourPods/Info.plist"] {
            let text = try read(path)
            XCTAssertTrue(text.contains("com.asecretcompany.yourpods.transcribe.*"), path)
            XCTAssertTrue(text.contains("com.asecretcompany.yourpods.refresh"), path)
        }
        let appSource = try read(app + "YourPodsApp.swift")
        let compact = appSource.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("BackgroundTranscriptJobRunner(inner:inner,scheduler:ContinuedProcessingScheduler(),"))
        XCTAssertTrue(compact.contains("ifnewPhase==.background{#ifos(iOS)macTranscriptComposition.sceneDidEnterBackground()"))
        XCTAssertTrue(compact.contains("ifnewPhase==.active{#ifos(iOS)macTranscriptComposition.sceneDidBecomeActive()"))
        XCTAssertTrue(compact.contains("awaitspeech.languageModelToDownload(for:episode)"))
    }

    func test_theLiveSchedulerHandsOffTheHandleBeforeSubmissionCanDeliverAGrant() throws {
        let source = try read(scheduler)
        guard let handoff = source.range(of: "didPrepare(handle)"),
              let submit = source.range(of: "try await BGTaskScheduler.shared.submitTaskRequest(") else {
            return XCTFail("The live scheduler must hand the runner its handle before invoking async submit")
        }
        XCTAssertLessThan(handoff.lowerBound, submit.lowerBound)
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot(from: rootAnchor).appendingPathComponent(path), encoding: .utf8)
    }
}
