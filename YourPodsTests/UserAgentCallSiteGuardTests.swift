import XCTest
@testable import YourPods

/// Scans app and watch sources for network call sites that cannot carry a
/// `User-Agent`, and for User-Agent strings that did not come from
/// ``HTTPUserAgent``.
///
/// The rule this enforces is not "the strings are correct" — `HTTPUserAgentTests`
/// covers that — it is "no call site can quietly opt out". A bare
/// `URLSession.shared.data(from:)` takes a URL, not a request, so it has
/// nowhere to hang a header: it identifies as CFNetwork's default and nothing
/// fails. That is the shape this codebase keeps re-growing, so it is checked
/// mechanically rather than by review.
final class UserAgentCallSiteGuardTests: XCTestCase {

    /// Source trees that make outbound requests. `YourPodsWidgets` is excluded
    /// deliberately: `WidgetArtworkLoader` reads from disk via ImageIO and the
    /// extension makes no network calls at all.
    private static let scannedTrees = ["YourPods/YourPods", "YourPodsWatch"]

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // …/YourPodsTests
        root.deleteLastPathComponent()   // repo root
        return root
    }

    private struct Hit: CustomStringConvertible {
        let file: String, line: Int, text: String
        var description: String { "\(file):\(line): \(text.trimmingCharacters(in: .whitespaces))" }
    }

    /// Every `.swift` line in the scanned trees, with provenance.
    private func scan(_ matches: (String) -> Bool) -> [Hit] {
        let root = repoRoot()
        var hits: [Hit] = []
        for tree in Self.scannedTrees {
            let base = root.appendingPathComponent(tree)
            guard let walker = FileManager.default.enumerator(
                at: base, includingPropertiesForKeys: nil) else {
                XCTFail("Could not walk \(tree) — the guard would be vacuous")
                continue
            }
            for case let url as URL in walker where url.pathExtension == "swift" {
                guard let body = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let name = url.path.replacingOccurrences(of: root.path + "/", with: "")
                for (i, line) in body.components(separatedBy: .newlines).enumerated()
                where matches(line) {
                    hits.append(Hit(file: name, line: i + 1, text: line))
                }
            }
        }
        return hits
    }

    /// Guards the scanner itself: if the walk silently found nothing, every
    /// assertion below would pass while checking nothing at all.
    func test_scannerActuallyReadsSource() {
        let anyURLSession = scan { $0.contains("URLSession") }
        XCTAssertGreaterThan(anyURLSession.count, 10,
                             "Scanner found almost no URLSession use — it is not reading the tree")
    }

    /// `data(from:)` takes a URL, so no header can be attached. Use
    /// `data(for:)` with a request carrying `applyYourPodsUserAgent()`.
    func test_noBareDataFromURL_inNetworkingSources() {
        let hits = scan { $0.contains(".data(from:") }
        XCTAssertTrue(hits.isEmpty,
                      "These fetch with a bare URL and cannot carry a User-Agent:\n"
                      + hits.map(\.description).joined(separator: "\n"))
    }

    /// Any line that names the header must source its value from
    /// `HTTPUserAgent`, never a literal. Catches both
    /// `setValue(_:forHTTPHeaderField:)` and `httpAdditionalHeaders`.
    func test_everyUserAgentHeaderComesFromHTTPUserAgent() {
        let hits = scan { $0.contains("\"User-Agent\"") && !$0.contains("HTTPUserAgent") }
        XCTAssertTrue(hits.isEmpty,
                      "These set a User-Agent that did not come from HTTPUserAgent:\n"
                      + hits.map(\.description).joined(separator: "\n"))
    }

    /// The three inconsistent strings this work replaced must not come back.
    func test_noLegacyUserAgentLiterals() {
        let legacy = ["\"YourPods/1.0\"", "\"YourPods/2.0\"", "\"YourPods/1.0 (iOS)\""]
        let hits = scan { line in legacy.contains { line.contains($0) } }
        XCTAssertTrue(hits.isEmpty,
                      "Legacy hardcoded User-Agent literals:\n"
                      + hits.map(\.description).joined(separator: "\n"))
    }
}
