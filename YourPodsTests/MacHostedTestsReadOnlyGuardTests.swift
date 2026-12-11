// YourPodsTests/MacHostedTestsReadOnlyGuardTests.swift
import XCTest

/// Mac tests run inside the Mac app itself: the same bundle ID, the same sandbox container
/// and app-group container as the YourPods Mac app on the machine running them. Unlike a
/// simulator, nothing isolates them. A test that writes defaults, SwiftData, the Keychain or
/// files writes the developer's real Mac library.
///
/// What this guard is: no Mac test names a writer. It can't follow calls, so it lists the entry
/// points a write takes, the low-level APIs and the app code that wraps them (the managers, the
/// store, `refreshAndSync`, the delegate's terminate path). A test that needs one needs the
/// isolated defaults suite and store first. Relaxing this guard is a deliberate
/// change, never an allow-list row.
///
/// It scans exactly the sources `project.yml` compiles into `YourPodsMacTests`, so a helper
/// shared into that target from `YourPodsTests` is covered too.
final class MacHostedTestsReadOnlyGuardTests: XCTestCase {

    static let writes = [
        // The low-level APIs.
        "UserDefaults.standard.set", "UserDefaults.standard.removeObject",
        "removePersistentDomain", "ModelContainer(", ".insert(", "safeSave(", ".save()",
        "KeychainHelper", "FileManager.default.removeItem", "FileManager.default.createFile",
        "FileManager.default.moveItem", "FileManager.default.copyItem", ".write(to:",
        ".write(toFile:", "createDirectory", "trashItem", "replaceItem", "setAttributes",
        "UserDefaults(", "@AppStorage",
        // The app code that wraps them: settings, the store, the queue, sync.
        "SettingsManager", "PodcastManager", "AudioManager", "PlayerManager", "DownloadManager",
        "SubscriptionManager", "EntitlementStore", "SyncStore", "ModelContext", "modelContext", "mainContext",
        "refreshAndSync",
        // BackgroundRefreshService's sync entry points: on the Mac its managers are wired.
        // The open paren keeps read-only names such as `performSyncStatus` from matching.
        "performForegroundSync(", "performSync(",
        // The delegate's terminate path saves positions and pushes the queue. The open paren keeps
        // `applicationShouldTerminateAfterLastWindowClosed` (a read-only answer) from matching.
        "applicationShouldTerminate(", "applicationWillTerminate(",
        // The lifecycle saves wrap the managers above, and the guard can't follow calls.
        "LifecycleSaves", "MacQuitCoordinator.live(",
    ]

    /// One line is a violation when its code names a writer. Single-line string literals are masked
    /// before the `//` split, so a `//` inside one (`"https://…"`) doesn't hide the rest of the line
    /// and a writer's name inside one isn't a call.
    static func violations(in source: String, file: String) -> [String] {
        // A local, not a static: Regex isn't Sendable, so a static one is a mode-6 error.
        let stringLiteral = /"(?:\\.|[^"\\])*"/
        return source.components(separatedBy: "\n").enumerated().compactMap { index, line in
            let code = line.replacing(stringLiteral, with: "\"\"").components(separatedBy: "//").first ?? ""
            guard let hit = writes.first(where: { code.contains($0) }) else { return nil }
            return "\(file):\(index + 1): `\(hit)`"
        }
    }

    /// The `- path:` entries under `sources:` of the `YourPodsMacTests` target in project.yml:
    /// that target's block runs to the next two-space key, and only `sources:` counts, so an
    /// `entitlements:` or `info:` path further down isn't a source.
    static func macTestSourcePaths(projectYML: String) -> [String] {
        var inTarget = false, inSources = false
        var paths: [String] = []
        for raw in projectYML.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = raw.prefix { $0 == " " }.count
            if indent <= 2 {
                inTarget = indent == 2 && ["YourPodsMacTests:", "YourPodsMenuBarKitTests:"].contains(trimmed)
                inSources = false
            } else if inTarget, indent == 4 {
                inSources = trimmed == "sources:"
            } else if inSources, trimmed.hasPrefix("- path:") {
                let value = trimmed.dropFirst("- path:".count).components(separatedBy: " #").first ?? ""
                paths.append(value.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")))
            }
        }
        return paths
    }

    func test_scanner_flagsWritersAndIgnoresText() {
        let rows: [(source: String, expected: Int)] = [
            // The low-level APIs.
            (#"UserDefaults.standard.set(1, forKey: "k")"#, 1),
            ("try context.save()", 1),
            // The ways a write goes through app code, or past the old spelling.
            ("let settings = SettingsManager(); settings.p3Enabled = false", 1),
            (#"UserDefaults(suiteName: "g")?.set(1, forKey: "k")"#, 1),
            (#""x".write(toFile: p, atomically: true, encoding: .utf8)"#, 1),
            ("delegate.applicationShouldTerminate(NSApp)", 1),
            ("let q = MacQuitCoordinator.live()", 1),
            ("LifecycleSaves.saveLocalState(player: p, audio: a, podcast: c)", 1),
            ("BackgroundRefreshService.shared.performForegroundSync()", 1),
            ("bg.performSync()", 1),
            // Fakes are allowed: a coordinator built over closures saves and pushes nothing.
            ("let q = MacQuitCoordinator(save: {}, push: {})", 0),
            // A `//` inside a string literal is not a comment, so the rest of the line is code.
            (#"let u = URL(string: "https://a")!; try d.write(to: u)"#, 1),
            // Not writes: comments, reads, a longer name, a name inside a string literal.
            ("// UserDefaults.standard.set is banned here", 0),
            (#"let v = UserDefaults.standard.bool(forKey: "k")"#, 0),
            ("#selector(NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:))", 0),
            (#"let note = "SettingsManager, safeSave( and .save() are writers""#, 0),
        ]
        for (source, expected) in rows {
            XCTAssertEqual(Self.violations(in: source, file: "F").count, expected, source)
        }
    }

    func test_macTestSourcePaths_areTheSourcesOfThatTargetOnly() {
        let yml = """
        targets:
          YourPodsTests:
            sources:
              - path: YourPodsTests
          YourPodsMacTests:
            type: bundle.unit-test
            sources:
              - path: YourPodsMacTests
                type: group
              # Shared with YourPodsTests.
              - path: YourPodsTests/Shared.swift
                type: file
            entitlements:
              path: YourPodsMacTests/Mac.entitlements
            info:
              path: YourPodsMacTests/Info.plist
          YourPodsWatch:
            sources:
              - path: YourPodsWatch
        """
        XCTAssertEqual(Self.macTestSourcePaths(projectYML: yml),
                       ["YourPodsMacTests", "YourPodsTests/Shared.swift"])
        XCTAssertEqual(Self.macTestSourcePaths(projectYML: "targets:\n  Other:\n    sources:\n      - path: X\n"), [])
    }

    func test_frameworkHostedRootIsEnumeratedAndWriterPositiveControlFires() {
        let yml = "targets:\n  YourPodsMenuBarKitTests:\n    sources:\n      - path: YourPodsMenuBarKitTests\n  YourPodsMenuBarKit:\n    sources:\n      - path: YourPodsMenuBarKit\n"
        XCTAssertEqual(Self.macTestSourcePaths(projectYML: yml), ["YourPodsMenuBarKitTests"])
        XCTAssertEqual(Self.violations(in: "UserDefaults.standard.set(1, forKey: key)", file: "YourPodsMenuBarKitTests/Fixture.swift").count, 1)
    }

    func test_macHostedTestsOnlyRead() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let yml = try String(contentsOf: repo.appendingPathComponent("project.yml"), encoding: .utf8)
        let paths = Self.macTestSourcePaths(projectYML: yml)
        XCTAssertTrue(paths.contains("YourPodsMenuBarKitTests"), "framework hosted tests must be scanned")
        XCTAssertTrue(paths.contains("YourPodsMacTests"),
                      "project.yml no longer lists YourPodsMacTests as a source of the Mac tests: \(paths)")
        XCTAssertTrue(paths.contains("YourPodsTests/AppIntentsCanonicalLines.swift"),
                      "project.yml no longer shares AppIntentsCanonicalLines.swift into the Mac tests: \(paths)")
        var files: [URL] = []
        for path in paths {
            let url = repo.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                XCTFail("project.yml lists \(path), which isn't there — the guard is misrooted")
                continue
            }
            if isDirectory.boolValue {
                let walker = try XCTUnwrap(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil),
                                           "Could not enumerate \(url.path) — the guard is misrooted")
                files += walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
            } else if url.pathExtension == "swift" {
                files.append(url)
            }
        }
        XCTAssertGreaterThan(files.count, 0, "No Mac test sources found — the guard is misrooted")
        var found: [String] = []
        for url in files {
            let relative = url.path.replacingOccurrences(of: repo.path + "/", with: "")
            found += Self.violations(in: try String(contentsOf: url, encoding: .utf8), file: relative)
        }
        XCTAssertTrue(found.isEmpty, "Mac-hosted tests name a writer, and run in the real Mac app's data:\n" + found.joined(separator: "\n"))
    }
}
