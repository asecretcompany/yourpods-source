import XCTest

/// `MPRemoteCommand.addTarget(handler:)` takes a block that is NOT `NS_SWIFT_SENDABLE`
/// (MPRemoteCommand.h, Xcode 27 SDK). A closure registered from a `@MainActor` type
/// therefore inherits main-actor isolation, and Swift 6 mode inserts a runtime check
/// that TRAPS if MediaPlayer ever calls the handler off the main thread (SE-0423).
/// Every handler in the app module must be `@Sendable` — no isolation, no check — and
/// reach the player through `performOnMainActor`.
///
/// `MPMediaItemArtwork(boundsSize:requestHandler:)` is the second needle (MPMediaItem.h: a plain
/// `UIImage *(^)(CGSize)` block, which MediaPlayer calls on its own queue). It trapped in the iOS
/// test run (`BUG IN CLIENT OF LIBDISPATCH`, SIGTRAP) and a regression is a silent `xcodebuild`
/// wedge, so this scan fails closed on it, in the app and in the Watch app. Write the closure on the
/// same line as the call, as `{ @Sendable _ in image }`.
final class RemoteCommandHandlerIsolationGuardTests: XCTestCase {

    /// 1-based line numbers of `.addTarget` handlers and `MPMediaItemArtwork(` handlers that are not `@Sendable`.
    func offenders(in source: String) -> [Int] {
        source.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let code = line.components(separatedBy: "//").first ?? line
            // The handler must be visible on the construction line, so a reviewer (and this scan) can see it.
            if code.contains("MPMediaItemArtwork(") {
                return code.contains("{ @Sendable") && !code.contains("@MainActor") ? nil : index + 1
            }
            // An explicit @MainActor keeps the executor check in the handler even with @Sendable.
            if code.contains("addTarget") && code.contains("@MainActor") { return index + 1 }
            // `.addTarget {` and the labeled `.addTarget(handler: {`. A brace on the next line leaves the
            // `.addTarget` line without `@Sendable`, so it is flagged too (fails closed). The selector form
            // `addTarget(_:action:)` takes no closure (UIControl shares the name), so it is left alone: it has an
            // `action:` label and no brace.
            guard code.contains(".addTarget"), !(code.contains("action:") && !code.contains("{")) else { return nil }
            return code.contains(".addTarget { @Sendable") || code.contains(".addTarget(handler: { @Sendable") ? nil : index + 1
        }
    }

    func test_scanner_flagsAnIsolatedHandler() {
        XCTAssertEqual(offenders(in: "c.playCommand.addTarget { [weak self] _ in"), [1])
        // The labeled form.
        XCTAssertEqual(offenders(in: "c.playCommand.addTarget(handler: { [weak self] _ in"), [1])
        // Brace on the next line: the `addTarget` line itself is flagged, which fails closed.
        XCTAssertEqual(offenders(in: "c.playCommand.addTarget\n    { [weak self] _ in"), [1])
        // A handler whose body has an `action:` argument is not the selector form.
        XCTAssertEqual(offenders(in: "c.playCommand.addTarget { [weak self] _ in self?.run(action: .play)"), [1])
    }

    func test_scanner_acceptsASendableHandler() {
        XCTAssertTrue(offenders(in: "c.playCommand.addTarget { @Sendable [weak self] _ in").isEmpty)
        XCTAssertTrue(offenders(in: "c.playCommand.addTarget(handler: { @Sendable [weak self] _ in").isEmpty)
        // The selector form (UIControl shares the name) takes no closure.
        XCTAssertTrue(offenders(in: "button.addTarget(self, action: #selector(tapped), for: .touchUpInside)").isEmpty)
    }

    func test_scanner_flagsAMainActorHandlerEvenWhenSendable() {
        XCTAssertEqual(offenders(in: "c.playCommand.addTarget { @Sendable @MainActor [weak self] _ in"), [1])
    }

    func test_EDGE_scanner_ignoresCommentedOutCode() {
        XCTAssertTrue(offenders(in: "// c.playCommand.addTarget { [weak self] _ in").isEmpty)
        XCTAssertTrue(offenders(in: "// MPMediaItemArtwork(boundsSize: s) { _ in image }").isEmpty)
    }

    func test_scanner_flagsAnIsolatedArtworkHandler() {
        XCTAssertEqual(offenders(in: "let a = MPMediaItemArtwork(boundsSize: image.size) { _ in image }"), [1])
        XCTAssertEqual(offenders(in: "let a = MPMediaItemArtwork(boundsSize: s, requestHandler: { _ in image })"), [1])
    }

    func test_EDGE_scanner_flagsAnArtworkHandlerNotOnTheConstructionLine() {
        XCTAssertEqual(offenders(in: "let a = MPMediaItemArtwork(boundsSize: size,"), [1])
    }

    func test_scanner_acceptsASendableArtworkHandler() {
        XCTAssertTrue(offenders(in: "let a = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }").isEmpty)
        XCTAssertTrue(offenders(in: "let a = MPMediaItemArtwork(boundsSize: s, requestHandler: { @Sendable _ in image })").isEmpty)
    }

    func test_scanner_flagsAMainActorArtworkHandlerEvenWhenSendable() {
        XCTAssertEqual(offenders(in: "let a = MPMediaItemArtwork(boundsSize: s) { @Sendable @MainActor _ in image }"), [1])
    }

    func test_EDGE_scanner_ignoresAnArtworkTypeMentionWithoutACall() {
        XCTAssertTrue(offenders(in: "let a = info[key] as? MPMediaItemArtwork").isEmpty)
    }

    func test_everyRemoteCommandHandlerIsSendable() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // (root, minimum Swift files): a misrooted scanner finds none, so each root has its own floor.
        // YourPods/YourPods holds ~245 Swift files, YourPodsWatch 13. The Watch's remote-command handlers sit
        // in `WatchAudioManager`, a plain NSObject: not isolated, so they carry no check today (SE-0423
        // sweep, 2026-10-01). They are scanned anyway, so a later `@MainActor` on `WatchAudioManager` turns an
        // un-`@Sendable` handler into a compile error here instead of a runtime trap on the wrist.
        let roots: [(String, Int)] = [("YourPods/YourPods", 200), ("YourPodsWatch", 8)]
        var found: [String] = []
        for (root, floor) in roots {
            let dir = repo.appendingPathComponent(root)
            guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else {
                return XCTFail("Could not enumerate \(dir.path) — scanner is misrooted")
            }
            var scanned = 0
            for case let url as URL in walker where url.pathExtension == "swift" {
                scanned += 1
                let text = try String(contentsOf: url, encoding: .utf8)
                found += offenders(in: text).map { "\(root)/\(url.lastPathComponent):\($0)" }
            }
            XCTAssertGreaterThan(scanned, floor, "\(root): scanned \(scanned) files — scanner is misrooted")
        }
        XCTAssertTrue(found.isEmpty, """
            Framework callbacks that would inherit main-actor isolation and trap in Swift 6 mode \
            if the framework calls them off main. Write `addTarget { @Sendable …` and do the work in \
            `performOnMainActor { … }`, and `MPMediaItemArtwork(boundsSize: …) { @Sendable _ in image }`:
            \(found.joined(separator: "\n"))
            """)
    }
}
