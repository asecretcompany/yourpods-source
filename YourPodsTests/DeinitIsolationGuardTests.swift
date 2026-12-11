import XCTest

/// No `deinit` in the app's sources reaches main-actor state through `MainActor.assumeIsolated`.
///
/// A `@MainActor` class's plain `deinit` is nonisolated: it runs on whichever thread drops the last reference. Nothing makes that
/// the main thread. `AudioManager.deinit` assumed it was ("@MainActor class deinit always runs on main") and wrapped its cleanup in
/// `MainActor.assumeIsolated`. When XCTest released a test's teardown closure on a cooperative-pool thread, that closure held the
/// last reference to a rig, and the chain `Rig.deinit` → `PlayerManager.deinit` → `AudioManager.deinit` ran off-main and trapped
/// in `dispatch_assert_queue` (`UltraUpNextScenarioTests`, twice in 68 class runs on 2026-11-10, the same stack each time).
///
/// Main-actor cleanup in a deinit belongs in an `isolated deinit`, which the runtime hops to the main actor. The trap itself
/// can't be the red here: a trap kills the test process and wedges `xcodebuild` instead of failing. So this scans the source.
final class DeinitIsolationGuardTests: XCTestCase {

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return root
    }

    /// The body of every `deinit` in `source` (from its opening brace to the matching close), brace-matched.
    private func deinitBodies(in source: String) -> [String] {
        var bodies: [String] = []
        var searchStart = source.startIndex
        while let declaration = source.range(of: "deinit", range: searchStart..<source.endIndex) {
            searchStart = declaration.upperBound
            let rest = source[declaration.upperBound...]
            guard let open = rest.firstIndex(where: { !$0.isWhitespace }), source[open] == "{" else { continue }
            var depth = 0
            var index = open
            while index < source.endIndex {
                if source[index] == "{" { depth += 1 }
                if source[index] == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                index = source.index(after: index)
            }
            guard index < source.endIndex else { continue }
            bodies.append(String(source[open...index]))
            searchStart = index
        }
        return bodies
    }

    func test_noDeinit_assumesMainActorIsolation() throws {
        let sources = repoRoot().appendingPathComponent("YourPods/YourPods")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            for body in deinitBodies(in: source) {
                scanned += 1
                if body.contains("assumeIsolated") { offenders.append(url.lastPathComponent) }
            }
        }
        XCTAssertGreaterThan(scanned, 0, "the scan found no deinit at all: re-point it at the app's sources")
        XCTAssertEqual(offenders, [], """
            A deinit reaches main-actor state through MainActor.assumeIsolated. A plain deinit runs on the thread that drops the \
            last reference, which need not be main, and assumeIsolated traps there. Use `isolated deinit` instead.
            """)
    }
}
