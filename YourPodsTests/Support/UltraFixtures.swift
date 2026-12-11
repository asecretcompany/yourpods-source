// YourPodsTests/Support/UltraFixtures.swift
import Foundation

/// Loads the vendored `ultra-*.json` fixtures from whichever test bundle compiled this file.
///
/// The fixtures are copied verbatim from the server's own fixtures into `YourPodsTests/Fixtures/ultra/`, among them
/// `ultra-clip-played-request.json` (it carries `canonical` for a moment and `canonicalTopic` for a topic),
/// `ultra-episode-topics-response.json` (the server's own topics fixture, which replaced the hand-written one this folder
/// held until then), the worker's two files (`ultra-transcript.json` and `ultra-chapters.json`), the four ratings
/// fixtures (`ultra-feedback-request`, `ultra-feedback-response`, `ultra-feedback-cleared-response` and
/// `ultra-episode-feedback-response`), `ultra-refusals.json`, `ultra-episode-redesign-response.json` (the five
/// episode-screen fields and `sponsors`), `ultra-showcase-response.json` (`GET /ultra/showcase`),
/// `ultra-follows-response.json` and `ultra-requests-response.json` (each row's `podcastTitle`),
/// `ultra-credits-enhanced-response.json` (`enhancedShares`) and `ultra-credits-yearly-response.json` (a yearly
/// subscriber's monthly `refillAt`; unlike the other credits files it holds its answer at `responses[0].body`).
/// A later server change is re-vendored on its own, byte for byte.
enum UltraFixtures {
    /// `name` without extension, e.g. "ultra-refusals".
    static func data(_ name: String) throws -> Data {
        guard let url = Bundle(for: UltraFixturesBundleToken.self).url(forResource: name, withExtension: "json") else {
            throw UltraFixtureError.missing(name)
        }
        return try Data(contentsOf: url)
    }

    /// The fixture parsed with `JSONSerialization` as a dictionary.
    static func object(_ name: String) throws -> [String: Any] {
        guard let parsed = try JSONSerialization.jsonObject(with: data(name)) as? [String: Any] else {
            throw UltraFixtureError.notAnObject(name)
        }
        return parsed
    }
}

/// A fixture that cannot be loaded. The description names the file, so a failing test says which.
private enum UltraFixtureError: Error, CustomStringConvertible {
    case missing(String)
    case notAnObject(String)

    var description: String {
        switch self {
        case .missing(let name):
            return "\(name).json is not in the test bundle (it lives under YourPodsTests/Fixtures/ultra and xcodegen lists it as a resource)"
        case .notAnObject(let name):
            return "\(name).json does not hold a JSON object at its top level"
        }
    }
}

private final class UltraFixturesBundleToken {}
