// YourPodsTests/MacLaunchHooksWiringTests.swift
import XCTest

/// The Mac app delegate installs P3's hooks. The Mac files aren't
/// compiled here; this reads their source.
final class MacLaunchHooksWiringTests: XCTestCase {
    private func delegateSource() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let url = root.appendingPathComponent("YourPods/YourPods/Mac/MacAppDelegate.swift")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The body of `func <name>(`, up to the next top-level `func` in the class.
    private func body(of name: String, in source: String) throws -> Substring {
        let start = try XCTUnwrap(source.range(of: "func \(name)("), "no func \(name)")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "\n    func ")?.lowerBound ?? rest.endIndex
        return rest[..<end]
    }

    func test_delegate_installsTheHooks() throws {
        let source = try delegateSource()
        let rows: [(function: String, call: String)] = [
            ("applicationDidFinishLaunching", "MacNowPlaying.install()"),
            ("applicationDidFinishLaunching", "MacBackgroundRefresh.shared.start()"),
            // Before any scene exists: the shared launch `.task` can reach `BadgeService` first.
            ("applicationWillFinishLaunching", "MacDockBadge.install()"),
            ("applicationDidBecomeActive", "MacDockBadge.appDidBecomeActive()"),
            ("applicationDidFinishLaunching", "MacAudioDeviceProbe.startIfRequested()"),
        ]
        for row in rows {
            XCTAssertTrue(try body(of: row.function, in: source).contains(row.call),
                          "\(row.function) doesn't call \(row.call)")
        }
        // Once, and early: installing again in didFinishLaunching would be a second, late install.
        XCTAssertFalse(try body(of: "applicationDidFinishLaunching", in: source).contains("MacDockBadge.install()"),
                       "applicationDidFinishLaunching still installs the Dock badge setter")
    }
}
