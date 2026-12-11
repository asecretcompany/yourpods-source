// YourPodsTests/ExplicitSendableGuardTests.swift
import XCTest

/// `AnyCodableValue` is recursive (`.array` and `.object` hold it again). Swift's implicit `Sendable`
/// for it depended on how the build split files into compile jobs. When the split fell one way, a
/// clean build failed with `#MutableGlobalVariable` on `PodcastSettings.useDefaults` and
/// `LayoutItem.quickActions`. When it fell the other way, the build was green. Adding any file could
/// flip it. So the conformance is declared, and this pins the declaration. The `mac-build` gate is
/// what proves the build.
final class ExplicitSendableGuardTests: XCTestCase {
    func test_anyCodableValue_declaresSendableExplicitly() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Models/YourPodsProModels.swift"),
                                encoding: .utf8)
        XCTAssertTrue(source.contains("enum AnyCodableValue: Codable, Hashable, Sendable {"),
                      "AnyCodableValue must declare Sendable, not rely on inference")
    }
}
