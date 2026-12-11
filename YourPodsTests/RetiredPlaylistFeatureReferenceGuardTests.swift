import XCTest

/// Keeps the retired curated-playlist product name and its app API routes out of the
/// current source tree while allowing ordinary playlist, clip, and segment terminology.
final class RetiredPlaylistFeatureReferenceGuardTests: XCTestCase {
    private static let retiredBrand = ["pod", "nado"].joined()
    private static let retiredRoute = "/api/yourpods/" + "playlists"
    private static let scannedRoots = [
        "YourPods", "YourPodsWatch", "YourPodsWidgets", "YourPodsComplication",
        "YourPodsMenuBarKit", "YourPodsTests", "YourPodsMacTests", "YourPodsMenuBarKitTests",
        "YourPods.xcodeproj",
    ]
    private static let rootFiles = [
        "README.md", "RELEASE_NOTES.md", "SPEC_COMPLIANCE.md", "project.yml",
    ]
    private static let textExtensions: Set<String> = [
        "swift", "md", "py", "sh", "bash", "zsh", "yml", "yaml", "json", "txt",
        "pbxproj", "xcstrings",
    ]

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    func test_currentProjectHasNoRetiredFeatureBrandOrRoutes() throws {
        var hits: [String] = []
        var scannedFiles = 0
        let manager = FileManager.default

        for relativeRoot in Self.scannedRoots {
            let root = repoRoot.appendingPathComponent(relativeRoot)
            guard manager.fileExists(atPath: root.path) else {
                XCTFail("missing scan root \(relativeRoot)")
                continue
            }
            var isDirectory: ObjCBool = false
            _ = manager.fileExists(atPath: root.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                guard let walker = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
                    XCTFail("could not scan \(relativeRoot)")
                    continue
                }
                for case let url as URL in walker {
                    let relativePath = url.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                    let components = relativePath.split(separator: "/")
                    if components.contains(where: { [".git", "build", "tmp"].contains(String($0)) }) {
                        walker.skipDescendants()
                        continue
                    }
                    inspect(url, relativeTo: repoRoot, scannedFiles: &scannedFiles, hits: &hits)
                }
            } else if Self.textExtensions.contains(root.pathExtension.lowercased()) {
                inspect(root, relativeTo: repoRoot, scannedFiles: &scannedFiles, hits: &hits)
            }
        }

        for relativePath in Self.rootFiles {
            let url = repoRoot.appendingPathComponent(relativePath)
            guard manager.fileExists(atPath: url.path) else { continue }
            inspect(url, relativeTo: repoRoot, scannedFiles: &scannedFiles, hits: &hits)
        }

        XCTAssertGreaterThan(scannedFiles, 300, "the scan read too few files: wrong repo root?")
        XCTAssertEqual(hits, [], "Retired feature references remain:\n" + hits.joined(separator: "\n"))
    }

    /// Positive control: the scanner's same content matcher still detects both references.
    func test_matchersDetectRetiredReferences() {
        XCTAssertTrue(Self.matchesRetiredReference("\(Self.retiredBrand)"))
        XCTAssertTrue(Self.matchesRetiredReference(Self.retiredRoute))
    }

    func test_inspectFindsRetiredBrandInShellFiles() throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retired-reference-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let contents = "#!/bin/sh\necho \(Self.retiredBrand)\n"
        for ext in ["sh", "bash", "zsh"] {
            let fixture = temporaryDirectory.appendingPathComponent("scan-fixture.\(ext)")
            try contents.write(to: fixture, atomically: true, encoding: .utf8)
            var scannedFiles = 0
            var hits: [String] = []
            inspect(fixture, relativeTo: temporaryDirectory, scannedFiles: &scannedFiles, hits: &hits)
            XCTAssertTrue(hits.contains(where: { $0.contains("2: echo \(Self.retiredBrand)") }),
                          "the guard must inspect .\(ext) references")
        }
    }

    private func inspect(_ url: URL, relativeTo root: URL, scannedFiles: inout Int,
                         hits: inout [String]) {
        let relativePath = url.path.replacingOccurrences(of: root.path + "/", with: "")
        if relativePath.lowercased().contains(Self.retiredBrand.lowercased()) {
            hits.append("\(relativePath): filename contains retired brand")
        }
        guard Self.textExtensions.contains(url.pathExtension.lowercased()),
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return }
        scannedFiles += 1
        for (index, line) in contents.components(separatedBy: .newlines).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if Self.matchesRetiredReference(line) {
                hits.append("\(relativePath):\(index + 1): \(trimmed)")
            }
        }
    }

    private static func matchesRetiredReference(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains(retiredBrand.lowercased()) || lower.contains(retiredRoute)
    }
}
