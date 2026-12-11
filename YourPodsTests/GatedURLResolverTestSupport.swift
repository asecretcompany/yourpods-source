import Foundation
@testable import YourPods

/// URL resolver that can hold a resolution open until the test releases it.
///
/// Redirect resolution is one of the two points where `AudioManager.playEpisode` suspends,
/// and the gap between them is where an older load can be overtaken by a newer one. Holding
/// a resolution open is what makes that interleave deterministic instead of timing-dependent:
/// the test waits for a load to actually *reach* its suspension point before starting
/// anything else, so there is no sleep and nothing to be flaky under parallel testing.
///
/// This mirrors the field shape exactly — a downloaded episode has no resolution step at all
/// (`playEpisode` takes the local-file branch), so it finishes while a streamed episode is
/// still in its redirect HEAD.
actor GatedURLResolver: EpisodeURLResolving {
    private var held: Set<String> = []
    private var arrived: Set<String> = []
    private var stubbed: [String: String] = [:]
    private var releaseContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var arrivalContinuations: [String: CheckedContinuation<Void, Never>] = [:]

    /// Resolution of `url` will suspend until `release(_:)` is called.
    func hold(_ url: String) {
        held.insert(url)
    }

    /// Resolution of `url` answers `resolvesTo` instead of echoing the input — the real
    /// resolver returns whatever the redirect chain ends at, including values
    /// `URL(string:)` rejects.
    func stub(_ url: String, resolvesTo: String) {
        stubbed[url] = resolvesTo
    }

    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        let answer = stubbed[originalUrl] ?? originalUrl
        guard held.contains(originalUrl) else { return answer }
        arrived.insert(originalUrl)
        arrivalContinuations.removeValue(forKey: originalUrl)?.resume()
        await withCheckedContinuation { continuation in
            releaseContinuations[originalUrl] = continuation
        }
        return answer
    }

    func invalidate(_ url: String) {}

    /// Suspends until a `resolveUrl` call for `url` has reached its hold.
    func waitUntilHolding(_ url: String) async {
        guard !arrived.contains(url) else { return }
        await withCheckedContinuation { continuation in
            arrivalContinuations[url] = continuation
        }
    }

    func release(_ url: String, keepHolding: Bool = true) {
        if !keepHolding { held.remove(url); arrived.remove(url) }
        releaseContinuations.removeValue(forKey: url)?.resume()
    }
}
