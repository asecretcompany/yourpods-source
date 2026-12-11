import XCTest
@testable import YourPods

/// Wire-format pin for `PATCH /api/yourpods/settings/profile/podcasts` (found by an audit).
///
/// `patchProfilePodcastSetting` called `performPOST` on this path, but the server registers
/// only GET and PATCH here — every call 405'd. `pushPodcastSettingsBatch`
/// already sends the batch form of the same path with `performPATCH`; this pins the
/// single-item form to the same verb, by inspecting the request the client actually puts on
/// the wire rather than a spy's recorded call.
///
/// ## Reachability, honestly stated
///
/// This is currently unreachable from production. `pushPodcastSetting` — the
/// `SyncClient`-conforming method that calls `patchProfilePodcastSetting` — has no direct
/// caller anywhere in the app; only `pushPodcastSettingsBatch` is called (by
/// `ProSyncOrchestrator`, pinned by `BatchPodcastSettingsSyncTests`). And
/// `YourPodsProClient.pushPodcastSettingsBatch` witnesses the `SyncClient` requirement with
/// an exactly-matching signature, so the protocol extension's own default implementation
/// (`SyncClient.swift`'s per-item fan-out through `pushPodcastSetting`) never runs for this
/// client. Fixed anyway: it is a landmine one signature drift away from live — the exact bug
/// class this codebase has shipped twice before (`getCurrentPlayback`), where an extra or
/// defaulted parameter stops a method from witnessing its protocol requirement and silently
/// falls through to a no-op (or here, a wrong-verb) default. `test_pushPodcastSetting_stillWitnessesTheProtocolRequirement_exactly`
/// below is what would catch that drift.
@MainActor
final class PatchProfilePodcastSettingWireTests: XCTestCase {

    // MARK: - Mock URLProtocol (captures the method and path from the real request)

    private final class MockURLProtocol: URLProtocol {
        nonisolated(unsafe) static var requestMethods: [String] = []
        nonisolated(unsafe) static var requestPaths: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.requestMethods.append(request.httpMethod ?? "")
            Self.requestPaths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private var session: URLSession!
    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        MockURLProtocol.requestMethods = []
        MockURLProtocol.requestPaths = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        client = YourPodsProClient(
            baseUrl: "https://api.yourpods.app",
            authProvider: StubAuthProvider(),
            session: session
        )
    }

    override func tearDown() async throws {
        MockURLProtocol.requestMethods = []
        MockURLProtocol.requestPaths = []
        session = nil
        client = nil
        try await super.tearDown()
    }

    // MARK: - The fix

    func test_patchProfilePodcastSetting_emitsPATCH_notPOST() async throws {
        try await client.patchProfilePodcastSetting(
            profileName: "default",
            podcastUrl: "https://feeds.example.com/podcast.xml",
            payload: ["autopilot": .string("off")]
        )

        XCTAssertEqual(MockURLProtocol.requestMethods, ["PATCH"],
                       "the server registers only GET and PATCH on /settings/profile/podcasts — a POST 405s every call")
        XCTAssertEqual(MockURLProtocol.requestPaths, ["/api/yourpods/settings/profile/podcasts"])
    }

    // MARK: - The witness, pinned exactly

    /// Calling through the `SyncClient` existential (as the protocol default's fan-out would)
    /// must still reach the real network path, not the protocol's own default — proving the
    /// witness signature matches `SyncClient.pushPodcastSetting` exactly.
    func test_pushPodcastSetting_stillWitnessesTheProtocolRequirement_exactly() async throws {
        let syncClient: SyncClient = client

        try await syncClient.pushPodcastSetting(
            profileName: "default",
            podcastUrl: "https://feeds.example.com/podcast.xml",
            payload: ["autopilot": .string("off")]
        )

        XCTAssertEqual(MockURLProtocol.requestMethods, ["PATCH"],
                       "dispatching through the SyncClient existential must still land on "
                       + "patchProfilePodcastSetting's real PATCH request — a signature drift "
                       + "that stopped this from witnessing the protocol requirement would silently "
                       + "fall through to the extension's no-op default instead, and no request "
                       + "would be captured at all")
    }
}
