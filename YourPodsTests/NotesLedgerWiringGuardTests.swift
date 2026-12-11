import XCTest
@testable import YourPods

/// The notes upload ledger only works if every caller passes a profile to record under.
///
/// `ledgerProfileId` defaults to `nil`, and `nil` means "no ledger": upload everything,
/// record nothing. The gPodder orchestrator passes it. The manual **Sync Now** button in
/// `NotesView` did not — so tapping it re-uploaded every note the user has ever written,
/// wrote no digests, and left the next background cycle with an unchanged ledger to
/// re-upload them all over again. On a Nextcloud instance over a phone connection that
/// is the difference between one PUT and several hundred.
///
/// A default parameter is invisible at the call site, which is exactly why this is a
/// source scan rather than a behavioural test: the failure mode is an argument nobody
/// wrote, and no runtime assertion can see the absence of a word.
final class NotesLedgerWiringGuardTests: XCTestCase {

    /// The two entry points that take a ledger. Both spellings appear as
    /// `<Service>.syncToNextcloud(` at their call sites.
    private static let entryPoints = ["NextcloudNotesService.syncToNextcloud(",
                                      "NextcloudNotesAPIService.syncToNextcloud("]

    private static let ledgerArgument = "ledgerProfileId:"

    /// This file names the entry points as string literals; scanning itself would
    /// report its own prose as an offending call site.
    private static let excludedFileName = "NotesLedgerWiringGuardTests.swift"

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()               // …/YourPodsTests
        root.deleteLastPathComponent()               // repo root
        return root
    }

    private func appSources() -> [URL] {
        let appRoot = repoRoot().appendingPathComponent("YourPods/YourPods")
        guard let walker = FileManager.default.enumerator(at: appRoot,
                                                          includingPropertiesForKeys: nil) else {
            return []
        }
        return walker.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .filter { $0.lastPathComponent != Self.excludedFileName }
    }

    /// Every `syncToNextcloud(` call in `source`, with its full argument list.
    ///
    /// The calls span several lines, so the argument list is collected by balancing
    /// parentheses from the opening one rather than by reading a single line.
    private func callSites(in source: String) -> [(line: Int, arguments: String)] {
        let lines = source.components(separatedBy: "\n")
        var sites: [(line: Int, arguments: String)] = []

        for (offset, line) in lines.enumerated() {
            guard Self.entryPoints.contains(where: { line.contains($0) }) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///"), !trimmed.hasPrefix("*") else { continue }

            var depth = 0
            var arguments = ""
            var started = false
            scan: for cursor in offset..<lines.count {
                for character in lines[cursor] {
                    if character == "(" { depth += 1; started = true }
                    if started { arguments.append(character) }
                    if character == ")" {
                        depth -= 1
                        if started && depth == 0 { break scan }
                    }
                }
                arguments.append("\n")
            }
            sites.append((line: offset + 1, arguments: arguments))
        }
        return sites
    }

    // MARK: - The guard

    func test_everyNotesSyncCallSite_passesALedgerProfile() throws {
        var offenders: [String] = []
        var total = 0

        for file in appSources() {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard Self.entryPoints.contains(where: { source.contains($0) }) else { continue }

            for site in callSites(in: source) {
                total += 1
                guard !site.arguments.contains(Self.ledgerArgument) else { continue }
                offenders.append("  \(file.lastPathComponent):\(site.line)")
            }
        }

        XCTAssertGreaterThanOrEqual(total, 2, """
            This guard found \(total) call site(s) — it is scanning for a spelling that no \
            longer exists, so it can no longer fail. Re-point `entryPoints` at the current \
            notes-sync entry points.
            """)

        XCTAssertTrue(offenders.isEmpty, """
            Notes sync called without `\(Self.ledgerArgument)`:
            \(offenders.joined(separator: "\n"))

            The parameter defaults to nil, and nil means no ledger: every note is uploaded \
            and no digest is recorded, so the next sync uploads them all again.
            """)
    }

    /// A tag pill filters what the screen shows; it must not decide what a sync overwrites on the server (VIEWB-2).
    func test_manualNextcloudSync_uploadsEveryNote_notTheTagFilteredList() throws {
        let source = try String(contentsOf: repoRoot().appendingPathComponent("YourPods/YourPods/Views/NotesView.swift"),
                                encoding: .utf8)
        let body = try XCTUnwrap(MainActorLibraryTraversalGuardTests.functionBody(named: "syncToNextcloud", in: source))
        XCTAssertFalse(body.contains("annotations: annotations,"),
                       "a tag filter must not decide what a sync overwrites on the server")
        XCTAssertTrue(body.contains("annotationService.getAllAnnotations()"))
    }
}
