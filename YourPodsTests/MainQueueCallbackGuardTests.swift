import XCTest

/// Closures that Swift 6 mode checks at run time (SE-0423) and that are safe only because of
/// the queue they are delivered on. A closure written in a
/// `@MainActor` type and handed to a module built without strict concurrency (Combine, Dispatch)
/// inherits main-actor isolation, so it traps if it ever runs off main. A trap in a test run is a
/// silent `xcodebuild` wedge, not a red test, so these delivery conditions are pinned here:
/// - every Combine `.sink` chain says `.receive(on: DispatchQueue.main)` (or `RunLoop.main`):
///   NotificationCenter publishers deliver on the posting thread, and AVAudioSession posts
///   interruptions and route changes off main;
/// - every operator closure ahead of that hop (`.map { … }` before `.receive(on:)`) is `@Sendable`:
///   an operator runs where its upstream delivered, so the hop covers only what follows it. The
///   note sheets' `ModelContext.didSave` `.map` trapped on every background save (26.10 crash);
/// - every SwiftUI `.onReceive` of a `publisher(for:)` chain hops to main inside its argument: SwiftUI runs the
///   action where the publisher delivers, and the action is formed in a `@MainActor` view;
/// - every `DispatchSource.makeTimerSource` says `queue: .main`, unless it is listed below with
///   the reason its handler carries no check;
/// - every WatchConnectivity send handler written in the app module is `@Sendable`: WCSession
///   calls them on a background queue.
final class MainQueueCallbackGuardTests: XCTestCase {

    /// Timers that may run off main, keyed by file name and the exact call, each with its reason.
    static let offMainTimers: [String: String] = [
        "WriteInstrumentation.swift|DispatchSource.makeTimerSource(queue: .global(qos: .utility))":
            "WriteInstrumentation is not actor-isolated and guards its state with a lock, so its handler carries no executor check",
    ]

    private func code(_ line: String) -> String {
        line.components(separatedBy: "//").first ?? line
    }

    private func receivesOnMain(_ line: String) -> Bool {
        line.contains(".receive(on: DispatchQueue.main)") || line.contains(".receive(on: RunLoop.main)")
    }

    /// 1-based lines of `.sink` calls whose chain has no `.receive(on:)` main. The chain is the `.sink`
    /// line, every `.`-led line above it, and the line that starts the chain.
    func sinkOffenders(in source: String) -> [Int] {
        let lines = source.components(separatedBy: "\n").map(code)
        return lines.indices.compactMap { index in
            guard lines[index].contains(".sink") else { return nil }
            var cursor = index
            while true {
                if receivesOnMain(lines[cursor]) { return nil }
                let isContinuation = lines[cursor].trimmingCharacters(in: .whitespaces).hasPrefix(".")
                guard isContinuation, cursor > 0 else { return index + 1 }
                cursor -= 1
            }
        }
    }

    /// 1-based lines of operator closures that a `publisher(for:)` chain runs before its main `.receive(on:)` and
    /// that aren't `@Sendable`. The chain is read from the publisher call until the hop, the end of the expression
    /// that holds it, or a line that doesn't continue it; a chain with no main hop is the `.sink` scanner's.
    func preHopClosureOffenders(in source: String) -> [Int] {
        let text = source.components(separatedBy: "\n").map(code).joined(separator: "\n")
        var offenders: [Int] = []
        var searchStart = text.startIndex
        while let anchor = text.range(of: "publisher(for:", range: searchStart..<text.endIndex) {
            searchStart = anchor.upperBound
            var depth = 1                            // inside the publisher call's own parentheses
            var closures: [String.Index] = []
            var cursor = anchor.upperBound
            while cursor < text.endIndex {
                let rest = text[cursor...]
                let character = text[cursor]
                if depth == 0, rest.hasPrefix(".receive(on: DispatchQueue.main)") || rest.hasPrefix(".receive(on: RunLoop.main)") {
                    offenders += closures.filter { !text[$0...].dropFirst().hasPrefix(" @Sendable") }
                        .map { brace in text[..<brace].filter { $0 == "\n" }.count + 1 }
                    break
                }
                if depth == 0, character == "\n",
                   !(rest.dropFirst().drop(while: \.isWhitespace).first == ".") { break }
                if "({[".contains(character) {
                    if depth == 0, character == "{" { closures.append(cursor) }
                    depth += 1
                } else if ")}]".contains(character) {
                    depth -= 1
                    if depth < 0 { break }
                }
                cursor = text.index(after: cursor)
            }
        }
        return offenders
    }

    /// 1-based lines of `.onReceive(…)` calls whose argument is a `publisher(for:)` chain with no main `.receive(on:)`.
    /// The argument is read to its closing parenthesis, so a hop elsewhere in the view doesn't cover it.
    func onReceiveOffenders(in source: String) -> [Int] {
        let text = source.components(separatedBy: "\n").map(code).joined(separator: "\n")
        var offenders: [Int] = []
        var searchStart = text.startIndex
        while let call = text.range(of: ".onReceive(", range: searchStart..<text.endIndex) {
            searchStart = call.upperBound
            var depth = 1
            var cursor = call.upperBound
            while cursor < text.endIndex, depth > 0 {
                if "({[".contains(text[cursor]) { depth += 1 } else if ")}]".contains(text[cursor]) { depth -= 1 }
                cursor = text.index(after: cursor)
            }
            let argument = String(text[call.upperBound..<cursor])
            if argument.contains("publisher(for:"), !receivesOnMain(argument) {
                offenders.append(text[..<call.lowerBound].filter { $0 == "\n" }.count + 1)
            }
        }
        return offenders
    }

    /// 1-based lines of `makeTimerSource` calls that don't say `queue: .main` and aren't allowlisted.
    func timerOffenders(in source: String, fileName: String) -> [Int] {
        source.components(separatedBy: "\n").map(code).enumerated().compactMap { index, line in
            guard let start = line.range(of: "DispatchSource.makeTimerSource(") else { return nil }
            if line.contains("queue: .main") || line.contains("queue: DispatchQueue.main") { return nil }
            let call = String(line[start.lowerBound...]).trimmingCharacters(in: .whitespaces)
            return Self.offMainTimers["\(fileName)|\(call)"] == nil ? index + 1 : nil
        }
    }

    /// 1-based lines of WatchConnectivity send handlers (the trailing closure after `replyHandler: nil)`,
    /// or a labeled `replyHandler:` / `errorHandler:` closure) that aren't `@Sendable` on that line.
    func watchHandlerOffenders(in source: String) -> [Int] {
        source.components(separatedBy: "\n").map(code).enumerated().compactMap { index, line in
            let opensHandler = line.contains("replyHandler: nil) {") || line.contains("errorHandler: {")
                || line.contains("replyHandler: {")
            guard opensHandler else { return nil }
            return line.contains("{ @Sendable") ? nil : index + 1
        }
    }

    // MARK: - Scanner self-tests

    func test_sinkScanner_flagsAChainWithoutAMainReceive() {
        XCTAssertEqual(sinkOffenders(in: "c = p\n    .sink { [weak self] _ in"), [2])
        XCTAssertEqual(sinkOffenders(in: "c = p.sink { [weak self] _ in"), [1])
        // A receive on another queue is not main.
        XCTAssertEqual(sinkOffenders(in: "c = p\n    .receive(on: DispatchQueue.global())\n    .sink { _ in"), [3])
    }

    func test_sinkScanner_acceptsAMainReceiveAnywhereInTheChain() {
        XCTAssertTrue(sinkOffenders(in: "c = p\n    .receive(on: DispatchQueue.main)\n    .sink { _ in").isEmpty)
        XCTAssertTrue(sinkOffenders(in: "c = p.receive(on: RunLoop.main)\n    .removeDuplicates()\n    .sink { _ in").isEmpty)
        XCTAssertTrue(sinkOffenders(in: "c = p.receive(on: DispatchQueue.main).sink { _ in").isEmpty)
    }

    func test_EDGE_sinkScanner_stopsAtTheChainStart() {
        // A main receive in an earlier statement doesn't cover a later chain.
        let source = "a = p.receive(on: DispatchQueue.main).sink { _ in }\nb = q\n    .sink { _ in"
        XCTAssertEqual(sinkOffenders(in: source), [3])
    }

    func test_EDGE_sinkScanner_ignoresCommentedOutCode() {
        XCTAssertTrue(sinkOffenders(in: "// c = p.sink { _ in").isEmpty)
    }

    func test_preHopScanner_flagsAnIsolatableClosureAheadOfTheHop() {
        let cases: [(name: String, source: String, expected: [Int])] = [
            ("a .map line", ".onReceive(c.publisher(for: n)\n    .map { S($0) }\n    .receive(on: DispatchQueue.main)) { s in", [2]),
            ("one line", "c.publisher(for: n).filter { $0.object == nil }.receive(on: RunLoop.main).sink { _ in", [1]),
            ("a closure over several lines", "c.publisher(for: n)\n    .map { note in\n        S(note)\n    }\n    .receive(on: DispatchQueue.main)", [2]),
            ("two operators", "c.publisher(for: n)\n    .compactMap { $0.object }\n    .map { S($0) }\n    .receive(on: DispatchQueue.main)", [2, 3]),
        ]
        for c in cases {
            XCTAssertEqual(preHopClosureOffenders(in: c.source), c.expected, c.name)
        }
    }

    func test_preHopScanner_acceptsSendableOperatorsAndClosuresAfterTheHop() {
        let cases: [(name: String, source: String)] = [
            ("a @Sendable .map", ".onReceive(c.publisher(for: n)\n    .map { @Sendable note in S(note) }\n    .receive(on: DispatchQueue.main)) { s in"),
            ("a closure after the hop", "c.publisher(for: n)\n    .receive(on: DispatchQueue.main)\n    .map { S($0) }\n    .sink { _ in"),
            ("a key path, no closure", "c.publisher(for: n)\n    .map(\\.userInfo)\n    .receive(on: DispatchQueue.main)"),
        ]
        for c in cases {
            XCTAssertTrue(preHopClosureOffenders(in: c.source).isEmpty, c.name)
        }
    }

    func test_EDGE_preHopScanner_endsTheChainWhereTheExpressionEnds() {
        // No hop inside the `.onReceive(…)` argument: its trailing action, and a later hop, are not this chain's.
        XCTAssertTrue(preHopClosureOffenders(in: ".onReceive(c.publisher(for: n)) { _ in }\n.task { }\nlet p = q.receive(on: DispatchQueue.main)").isEmpty)
        // A statement that doesn't continue the chain ends it.
        XCTAssertTrue(preHopClosureOffenders(in: "let p = c.publisher(for: n)\nlet m = p.map { S($0) }.receive(on: DispatchQueue.main)").isEmpty)
        // Commented-out code is not read.
        XCTAssertTrue(preHopClosureOffenders(in: "// c.publisher(for: n).map { S($0) }.receive(on: DispatchQueue.main)").isEmpty)
    }

    func test_onReceiveScanner_flagsANotificationChainWithoutAMainHop() {
        let cases: [(name: String, source: String, expected: [Int])] = [
            ("one line", ".onReceive(NotificationCenter.default.publisher(for: n)) { _ in", [1]),
            ("over several lines", "Text(t)\n    .onReceive(c\n        .publisher(for: n)\n        .map { @Sendable _ in 1 }) { _ in", [2]),
            ("a hop to another queue", ".onReceive(c.publisher(for: n).receive(on: DispatchQueue.global())) { _ in", [1]),
        ]
        for c in cases {
            XCTAssertEqual(onReceiveOffenders(in: c.source), c.expected, c.name)
        }
    }

    func test_onReceiveScanner_acceptsAMainHop_andOtherPublishers() {
        let cases: [(name: String, source: String)] = [
            ("a main hop", ".onReceive(c.publisher(for: n).receive(on: DispatchQueue.main)) { _ in"),
            ("a run-loop hop over lines", ".onReceive(c.publisher(for: n)\n    .receive(on: RunLoop.main)) { _ in"),
            ("not publisher(for:)", ".onReceive(timer) { _ in"),
            ("commented out", "// .onReceive(c.publisher(for: n)) { _ in"),
        ]
        for c in cases {
            XCTAssertTrue(onReceiveOffenders(in: c.source).isEmpty, c.name)
        }
    }

    func test_EDGE_onReceiveScanner_readsOnlyItsOwnArgument() {
        // A hop in the action or in a later modifier doesn't cover the publisher.
        let source = ".onReceive(c.publisher(for: n)) { _ in x = 1 }\n.onReceive(q.receive(on: DispatchQueue.main)) { _ in }"
        XCTAssertEqual(onReceiveOffenders(in: source), [1])
    }

    func test_timerScanner_flagsAnOffMainTimer() {
        XCTAssertEqual(timerOffenders(in: "let t = DispatchSource.makeTimerSource(queue: .global())", fileName: "AudioManager.swift"), [1])
        XCTAssertEqual(timerOffenders(in: "let t = DispatchSource.makeTimerSource()", fileName: "AudioManager.swift"), [1])
    }

    func test_timerScanner_acceptsAMainTimer() {
        XCTAssertTrue(timerOffenders(in: "let t = DispatchSource.makeTimerSource(queue: .main)", fileName: "AudioManager.swift").isEmpty)
    }

    func test_EDGE_timerScanner_allowlistIsScopedToFileAndCall() {
        let call = "let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))"
        XCTAssertTrue(timerOffenders(in: call, fileName: "WriteInstrumentation.swift").isEmpty)
        // The same call in another file is not covered.
        XCTAssertEqual(timerOffenders(in: call, fileName: "AudioManager.swift"), [1])
    }

    func test_watchHandlerScanner_flagsAnIsolatableHandler() {
        XCTAssertEqual(watchHandlerOffenders(in: "session.sendMessage(m, replyHandler: nil) { error in"), [1])
        XCTAssertEqual(watchHandlerOffenders(in: "    errorHandler: { [self] error in"), [1])
        XCTAssertEqual(watchHandlerOffenders(in: "    replyHandler: { reply in"), [1])
    }

    func test_watchHandlerScanner_acceptsASendableHandler() {
        XCTAssertTrue(watchHandlerOffenders(in: "session.sendMessage(m, replyHandler: nil) { @Sendable error in").isEmpty)
        XCTAssertTrue(watchHandlerOffenders(in: "    errorHandler: { @Sendable [self] error in").isEmpty)
    }

    func test_EDGE_watchHandlerScanner_ignoresTheDelegateParameter() {
        let delegate = "func session(_ s: WCSession, didReceiveMessage m: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {"
        XCTAssertTrue(watchHandlerOffenders(in: delegate).isEmpty)
    }

    // MARK: - The app module

    func test_appModuleCallbacksAreDeliveredWhereTheirCheckHolds() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let dir = repo.appendingPathComponent("YourPods/YourPods")
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else {
            return XCTFail("Could not enumerate \(dir.path) — scanner is misrooted")
        }
        var scanned = 0
        var found: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            let name = url.lastPathComponent
            found += sinkOffenders(in: text).map { "\(name):\($0) .sink without .receive(on: DispatchQueue.main)" }
            found += preHopClosureOffenders(in: text).map { "\(name):\($0) operator closure ahead of .receive(on:) main without @Sendable" }
            found += onReceiveOffenders(in: text).map { "\(name):\($0) .onReceive of a publisher(for:) without .receive(on:) main" }
            found += timerOffenders(in: text, fileName: name).map { "\(name):\($0) makeTimerSource without queue: .main" }
            found += watchHandlerOffenders(in: text).map { "\(name):\($0) WatchConnectivity handler without @Sendable" }
        }
        // YourPods/YourPods holds ~245 Swift files; a misrooted scanner finds none.
        XCTAssertGreaterThan(scanned, 200, "scanned \(scanned) files — scanner is misrooted")
        XCTAssertTrue(found.isEmpty, """
            Callbacks that inherit main-actor isolation in Swift 6 mode and trap if delivered off main. \
            Receive Combine chains on DispatchQueue.main (inside an .onReceive argument too), write operator \
            closures ahead of that hop as { @Sendable … }, create timers with queue: .main (or allowlist one with its reason), and write \
            WatchConnectivity handlers as { @Sendable … }:
            \(found.joined(separator: "\n"))
            """)
    }
}
