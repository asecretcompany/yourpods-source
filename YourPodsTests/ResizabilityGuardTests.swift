import XCTest
@testable import YourPods

/// Scene geometry drives navigation. Device identity is allowed only for copy and install facts.
final class ResizabilityGuardTests: XCTestCase {
    private static let patterns = [
        #"\bUIScreen\b"#,
        #"\bUIWindow\s*\(\s*frame\s*:"#,
        #"\b(?:screen|mainScreen)\s*\.\s*(?:bounds|nativeBounds|size|width|height)\b"#,
        #"\b(?:interfaceOrientation|deviceOrientation|statusBarOrientation|userInterfaceIdiom)\b"#,
        #"\bUIDevice\s*\.\s*current\s*\.\s*orientation\b"#,
        #"\.\s*orientation\s*\.\s*(?:isPortrait|isLandscape)\b"#,
    ]

    private static func hits(_ source: String) -> [String] {
        let code = String(SourceScanning.masked(source))
        return patterns.flatMap { pattern in
            let regex = try! NSRegularExpression(pattern: pattern)
            return regex.matches(in: code, range: NSRange(code.startIndex..., in: code)).map {
                String(code[Range($0.range, in: code)!])
            }
        }
    }

    func test_detector_findsScreenSizingWindowFramesOrientationAndIdiom_inIOSArm() {
        let fixtures = [
            "let width = UIScreen . main . bounds.width",
            "let screens = UIScreen.screens",
            "let window = UIWindow ( frame : frame)",
            "let height = screen . nativeBounds.height",
            "let bounds = windowScene.screen.bounds",
            "let landscape = windowScene.interfaceOrientation.isLandscape",
            "let orientation = UIDevice . current . orientation",
            "let landscape = device.orientation.isLandscape",
            "#if os(iOS)\nlet pad = UIDevice.current.userInterfaceIdiom == .pad\n#endif",
        ]
        for fixture in fixtures {
            XCTAssertFalse(Self.hits(fixture).isEmpty, fixture)
        }
    }

    func test_detector_ignoresCommentsStringsAndLegitimateSceneScreenAccess() {
        let fixture = """
        // UIScreen.main.bounds
        /* UIWindow(frame: frame) and UIDevice.current.userInterfaceIdiom */
        let explanation = "windowScene.interfaceOrientation and screen.bounds"
        let scale = windowScene.screen.scale
        let frame = geometry.size
        """
        XCTAssertTrue(Self.hits(fixture).isEmpty)
    }

    func test_production_usesContainerGeometry_andOnlyTwoDocumentedNonLayoutIdiomReads() throws {
        let sources = try SourceScanning.swiftSources(under: [
            "YourPods/YourPods", "YourPodsWatch", "YourPodsWidgets",
            "YourPodsComplication", "YourPodsMenuBarKit",
        ], testFile: #filePath)
        XCTAssertGreaterThan(sources.count, 100)
        // Exact expressions and counts, never whole-file exemptions. Changing either requires review.
        let allowed = [
            "YourPods/YourPods/Models/SyncChoiceCopy.swift":
                "UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone",
            "YourPods/YourPods/Utilities/InstallIdentity.swift":
                "UIDevice.current.userInterfaceIdiom == .pad ? \"iPad\" : \"iPhone\"",
        ]
        var seen: Set<String> = []
        for (path, source) in sources {
            var code = String(SourceScanning.masked(source)).filter { !$0.isWhitespace }
            if let expression = allowed[path] {
                let exact = String(SourceScanning.masked(expression)).filter { !$0.isWhitespace }
                let count = code.components(separatedBy: exact).count - 1
                XCTAssertEqual(count, 1, "Documented non-layout expression changed: \(path)")
                seen.insert(path)
                if let range = code.range(of: exact) { code.removeSubrange(range) }
            }
            XCTAssertTrue(Self.hits(code).isEmpty,
                          "\(path): prohibited sizing/orientation/layout-idiom access: \(Self.hits(code))")
        }
        XCTAssertEqual(seen, Set(allowed.keys))
    }
}
