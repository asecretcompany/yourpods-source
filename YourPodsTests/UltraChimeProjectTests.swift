// YourPodsTests/UltraChimeProjectTests.swift
import XCTest
import CryptoKit
@testable import YourPods

/// The topic jump's chime is in the repo, byte for byte the server's, and both apps ship it.
///
/// The server owns the chime (`GET /s/assets/topic-jump.mp3`)
/// and pins its SHA-256. This app plays the same bytes: `UltraChime.sha256` is the contract's value, the file
/// under `YourPods/YourPods/Resources/Sounds/` hashes to it, and the generated Xcode project copies it into the
/// `YourPods` (iOS) and `YourPodsMac` bundles. `UltraChime.bundledURL` asks the main bundle for it with no
/// subdirectory, so the file has to arrive as a flat resource and not inside a folder reference.
///
/// These read the repo's files, not a built bundle, so they run without a simulator. What is in the built
/// app's bundle is `UltraChimeAssetTests`.
final class UltraChimeProjectTests: XCTestCase {

    /// The server contract's SHA-256 of the chime, typed here from the contract. It is the independent copy:
    /// moving `UltraChime.sha256` and the file together to something else still fails this.
    static let contractSHA256 = "b3e24c08fe65f56ee4d4d8d66e7ad1ce320896dbd889198372f154d8da34efbc"

    static let chimePath = "YourPods/YourPods/Resources/Sounds/topic-jump.mp3"

    // MARK: - The bytes

    func test_thePinnedHash_isContract1011sValue() {
        XCTAssertEqual(UltraChime.sha256, Self.contractSHA256)
    }

    func test_theChimeInTheRepo_isTheServersBytes() throws {
        let data = try XCTUnwrap(try? Data(contentsOf: Self.repoRoot().appendingPathComponent(Self.chimePath)),
                                 "\(Self.chimePath) is not in the repo")
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, Self.contractSHA256, "\(Self.chimePath) must be the bytes the server contract pins")
    }

    // MARK: - Both apps ship it

    func test_theIOSAndTheMacApp_bothCopyTheChimeAsAFlatAudioResource() throws {
        let pbxproj = try String(contentsOf: Self.repoRoot().appendingPathComponent("YourPods.xcodeproj/project.pbxproj"),
                                 encoding: .utf8)
        for target in ["YourPods", "YourPodsMac"] {
            let files = try XCTUnwrap(Self.resourceFiles(ofTarget: target, inPbxproj: pbxproj),
                                      "\(target) has no Resources build phase in project.pbxproj")
            let chimes = files.filter { $0.name == "topic-jump.mp3" }
            XCTAssertEqual(chimes.count, 1, "\(target) must copy topic-jump.mp3 exactly once; its Resources phase holds \(files.map(\.name))")
            XCTAssertEqual(chimes.first?.fileType, "audio.mp3",
                           "\(target): topic-jump.mp3 must be a file, not a folder reference (UltraChime.bundledURL passes no subdirectory)")
        }
    }

    // MARK: - The reader

    func test_theResourcesPhaseReader_readsOnlyTheTargetsResourcesPhase() {
        let rows: [(target: String, expected: [ProjectFile]?)] = [
            ("WithChime", [.init(name: "topic-jump.mp3", fileType: "audio.mp3")]),
            ("ChimeOnlyInSources", []),
            ("ChimeAsFolder", [.init(name: "Sounds", fileType: "folder")]),
            ("NoResourcesPhase", nil),
            ("NoSuchTarget", nil),
        ]
        for row in rows {
            XCTAssertEqual(Self.resourceFiles(ofTarget: row.target, inPbxproj: Self.sampleProject), row.expected, row.target)
        }
    }

    // MARK: - Reading project.pbxproj

    struct ProjectFile: Equatable {
        let name: String
        let fileType: String
    }

    /// The files a target's Resources build phase copies, or nil when the target or its Resources phase is not
    /// there. It follows the ids, not the comments Xcode writes beside them: the target's `buildPhases` list,
    /// the `PBXResourcesBuildPhase` among them, its build files, and each build file's file reference.
    static func resourceFiles(ofTarget target: String, inPbxproj text: String) -> [ProjectFile]? {
        let targets = objects(ofType: "PBXNativeTarget", in: text)
        guard let native = targets.first(where: { $0.body.contains("\n\t\t\tname = \(target);\n") }) else { return nil }
        let phases = objects(ofType: "PBXResourcesBuildPhase", in: text)
        let phaseIDs = Set(ids(in: native.body, after: "buildPhases = ("))
        guard let phase = phases.first(where: { phaseIDs.contains($0.id) }) else { return nil }

        let buildFiles = Dictionary(objects(ofType: "PBXBuildFile", in: text).map { ($0.id, $0.body) }, uniquingKeysWith: { first, _ in first })
        let references = Dictionary(objects(ofType: "PBXFileReference", in: text).map { ($0.id, $0.body) }, uniquingKeysWith: { first, _ in first })
        return ids(in: phase.body, after: "files = (").compactMap { buildFileID -> ProjectFile? in
            guard let reference = buildFiles[buildFileID].flatMap({ field("fileRef", in: $0) }),
                  let body = references[reference], let name = field("path", in: body) else { return nil }
            return ProjectFile(name: name, fileType: field("lastKnownFileType", in: body) ?? field("explicitFileType", in: body) ?? "")
        }
    }

    /// The objects of one `isa` in a pbxproj: each is `\t\t<24 hex id> /* name */ = {…};`, on one line or
    /// across several, closed by a line that is exactly `\t\t};`.
    static func objects(ofType isa: String, in text: String) -> [(id: String, body: String)] {
        var found: [(id: String, body: String)] = []
        var openID: String?
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            if let id = openID {
                lines.append(line)
                guard line == "\t\t};" else { continue }
                let body = lines.joined(separator: "\n")
                if body.contains("isa = \(isa);") { found.append((id, body)) }
                openID = nil
            } else if line.hasPrefix("\t\t"), !line.hasPrefix("\t\t\t"), let id = objectID(startingAt: line) {
                if line.hasSuffix("};") {
                    if line.contains("isa = \(isa);") { found.append((id, line)) }
                } else if line.hasSuffix("= {") {
                    openID = id
                    lines = [line]
                }
            }
        }
        return found
    }

    private static func objectID(startingAt line: String) -> String? {
        let token = line.dropFirst(2).prefix { $0 != " " }
        let isHex = token.allSatisfy { $0.isHexDigit && !$0.isLowercase }
        return token.count == 24 && isHex ? String(token) : nil
    }

    /// The 24-hex ids listed in the parenthesised list that starts at `marker`, up to its closing `);`.
    private static func ids(in body: String, after marker: String) -> [String] {
        guard let start = body.range(of: marker) else { return [] }
        var out: [String] = []
        for line in body[start.upperBound...].components(separatedBy: "\n").dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == ");" { break }
            if let id = objectID(startingAt: "\t\t" + trimmed) { out.append(id) }
        }
        return out
    }

    /// The value of `key = value;` in an object's text, without quotes, or nil.
    private static func field(_ key: String, in body: String) -> String? {
        guard let range = body.range(of: "\(key) = ") else { return nil }
        let rest = body[range.upperBound...]
        guard let end = rest.firstIndex(of: ";") else { return nil }
        var value = String(rest[..<end])
        if let comment = value.range(of: " /*") { value = String(value[..<comment.lowerBound]) }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    // MARK: - Where the repo is

    /// The repo root, found by climbing from this file until `project.yml` is beside `YourPods.xcodeproj`.
    /// The symlink is resolved first, so a host-side harness that links this file in still finds the repo.
    static func repoRoot(from file: String = #filePath) -> URL {
        var url = URL(fileURLWithPath: file).resolvingSymlinksInPath()
        while url.path != "/" {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("project.yml").path) { return url }
        }
        return URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: - A small project to read

    /// Four targets: one copies the chime as a file, one lists it only in its Sources phase, one copies a folder
    /// reference named `Sounds`, and one has no Resources phase.
    private static let sampleProject: String = [
        "/* Begin PBXBuildFile section */",
        "\t\tA00000000000000000000001 /* topic-jump.mp3 in Resources */ = {isa = PBXBuildFile; fileRef = F00000000000000000000001 /* topic-jump.mp3 */; };",
        "\t\tA00000000000000000000002 /* topic-jump.mp3 in Sources */ = {isa = PBXBuildFile; fileRef = F00000000000000000000001 /* topic-jump.mp3 */; };",
        "\t\tA00000000000000000000003 /* Sounds in Resources */ = {isa = PBXBuildFile; fileRef = F00000000000000000000002 /* Sounds */; };",
        "/* End PBXBuildFile section */",
        "/* Begin PBXFileReference section */",
        "\t\tF00000000000000000000001 /* topic-jump.mp3 */ = {isa = PBXFileReference; lastKnownFileType = audio.mp3; path = \"topic-jump.mp3\"; sourceTree = \"<group>\"; };",
        "\t\tF00000000000000000000002 /* Sounds */ = {isa = PBXFileReference; lastKnownFileType = folder; path = Sounds; sourceTree = \"<group>\"; };",
        "/* End PBXFileReference section */",
        "/* Begin PBXNativeTarget section */",
        target("E00000000000000000000001", "WithChime", phases: ["C00000000000000000000001"]),
        target("E00000000000000000000002", "ChimeOnlyInSources", phases: ["C00000000000000000000002", "C00000000000000000000003"]),
        target("E00000000000000000000003", "ChimeAsFolder", phases: ["C00000000000000000000004"]),
        target("E00000000000000000000004", "NoResourcesPhase", phases: ["C00000000000000000000005"]),
        "/* End PBXNativeTarget section */",
        "/* Begin PBXResourcesBuildPhase section */",
        phase("C00000000000000000000001", "PBXResourcesBuildPhase", files: ["A00000000000000000000001"]),
        phase("C00000000000000000000003", "PBXResourcesBuildPhase", files: []),
        phase("C00000000000000000000004", "PBXResourcesBuildPhase", files: ["A00000000000000000000003"]),
        "/* End PBXResourcesBuildPhase section */",
        "/* Begin PBXSourcesBuildPhase section */",
        phase("C00000000000000000000002", "PBXSourcesBuildPhase", files: ["A00000000000000000000002"]),
        phase("C00000000000000000000005", "PBXSourcesBuildPhase", files: []),
        "/* End PBXSourcesBuildPhase section */",
    ].joined(separator: "\n")

    private static func target(_ id: String, _ name: String, phases: [String]) -> String {
        ["\t\t\(id) /* \(name) */ = {", "\t\t\tisa = PBXNativeTarget;", "\t\t\tbuildPhases = ("]
            .joined(separator: "\n")
            + phases.map { "\n\t\t\t\t\($0) /* phase */," }.joined()
            + "\n\t\t\t);\n\t\t\tname = \(name);\n\t\t\tproductName = \(name);\n\t\t};"
    }

    private static func phase(_ id: String, _ isa: String, files: [String]) -> String {
        "\t\t\(id) /* phase */ = {\n\t\t\tisa = \(isa);\n\t\t\tfiles = ("
            + files.map { "\n\t\t\t\t\($0) /* file */," }.joined()
            + "\n\t\t\t);\n\t\t};"
    }
}
