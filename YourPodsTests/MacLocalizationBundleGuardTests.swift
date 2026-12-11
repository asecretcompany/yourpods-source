import XCTest

/// The Mac app must keep shipping English and the five translations. Two ways to lose them quietly:
/// `knownRegions` loses a language, or the Mac target excludes a catalog from its sources. The
/// built-bundle half is `YourPodsMacTests/MacBundleLocalizationTests`.
final class MacLocalizationBundleGuardTests: XCTestCase {

    /// The entries of `knownRegions = ( … );` in a `.pbxproj`.
    static func knownRegions(inPBXProj text: String) -> [String] {
        guard let start = text.range(of: "knownRegions = ("),
              let end = text.range(of: ");", range: start.upperBound..<text.endIndex) else { return [] }
        return text[start.upperBound..<end.lowerBound]
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The `excludes:` entries under the `YourPodsMac` target's `sources:` in `project.yml`.
    static func macSourceExcludes(projectYML: String) -> [String] {
        var inTarget = false, inSources = false, inExcludes = false
        var excludes: [String] = []
        for raw in projectYML.components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = raw.prefix { $0 == " " }.count
            if indent <= 2 {
                inTarget = indent == 2 && trimmed == "YourPodsMac:"
                inSources = false; inExcludes = false
            } else if inTarget, indent == 4 {
                inSources = trimmed == "sources:"
                inExcludes = false
            } else if inSources, trimmed.hasPrefix("- path:") {
                inExcludes = false
            } else if inSources, trimmed == "excludes:" {
                inExcludes = true
            } else if inSources, inExcludes, trimmed.hasPrefix("- ") {
                let value = trimmed.dropFirst(2).components(separatedBy: " #").first ?? ""
                excludes.append(value.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")))
            }
        }
        return excludes
    }

    func test_parsers_readTheFixtures() {
        let pbx = """
        knownRegions = (
            Base,
            de,
            en,
        );
        mainGroup = ABC;
        """
        XCTAssertEqual(Self.knownRegions(inPBXProj: pbx), ["Base", "de", "en"])
        XCTAssertEqual(Self.knownRegions(inPBXProj: "nothing here"), [])

        let yml = """
        targets:
          YourPods:
            sources:
              - path: YourPods/YourPods
                excludes:
                  - "Mac/**"
          YourPodsMac:
            sources:
              - path: YourPods/YourPods
                type: group
                excludes:
                  - "Services/CarPlayService.swift"   # no CarPlay on the Mac
                  - 'Localizable.xcstrings'
              - path: YourPods/GoogleService-Info.plist
                type: file
            settings:
              base:
                X: y
          YourPodsWatch:
            sources:
              - path: W
                excludes:
                  - "nope"
        """
        XCTAssertEqual(Self.macSourceExcludes(projectYML: yml), ["Services/CarPlayService.swift", "Localizable.xcstrings"])
    }

    func test_knownRegions_listEnglishAndTheFiveTranslations() throws {
        let repo = SourceScanning.repoRoot()
        let pbx = try String(contentsOf: repo.appendingPathComponent("YourPods.xcodeproj/project.pbxproj"), encoding: .utf8)
        let regions = Set(Self.knownRegions(inPBXProj: pbx))
        XCTAssertFalse(regions.isEmpty, "no knownRegions block found — the parser or the project moved")
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            XCTAssertTrue(regions.contains(language), "\(language) is not a known region: \(regions.sorted())")
        }
    }

    func test_theMacTarget_excludesNoCatalog() throws {
        let repo = SourceScanning.repoRoot()
        let yml = try String(contentsOf: repo.appendingPathComponent("project.yml"), encoding: .utf8)
        let excludes = Self.macSourceExcludes(projectYML: yml)
        XCTAssertTrue(excludes.contains("Services/CarPlayService.swift"),
                      "the parser did not find the Mac target's excludes (\(excludes)) — it is blind")
        let hidden = excludes.filter { entry in
            ["xcstrings", "lproj", "Localizable", "InfoPlist", "AppShortcuts"].contains { entry.contains($0) }
        }
        XCTAssertEqual(hidden, [], "the Mac target excludes localization files, so its bundle loses languages")
    }
}
