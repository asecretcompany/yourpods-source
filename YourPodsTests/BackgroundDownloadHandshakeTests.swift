import XCTest
import UIKit
@testable import YourPods

/// The background-download handshake.
///
/// `DownloadManager` sets `sessionSendsLaunchEvents = true`, which asks iOS to
/// relaunch the app *into the background* when a queued download finishes. iOS then
/// hands the app a completion handler that MUST be called once the session has
/// delivered its events. Dropping it leaves the system holding a background
/// assertion and makes it progressively defer later launches for this app.
///
/// These tests drive the real production entry point — `AppDelegate`'s
/// `application(_:handleEventsForBackgroundURLSession:completionHandler:)` — rather
/// than the routing helper underneath it, so a break anywhere along the chain
/// (delegate → registry → live manager → session-finished drain) shows up red.
@MainActor
final class BackgroundDownloadHandshakeTests: XCTestCase {

    /// Counts handler invocations from inside an escaping closure without
    /// capturing a mutable local.
    private final class CallCounter {
        var count = 0
        func fire() { count += 1 }
    }

    private var delegate: AppDelegate!

    override func setUp() async throws {
        try await super.setUp()
        delegate = AppDelegate()
        DownloadManager.current = nil
        DownloadManager.pendingBackgroundSessionCompletionHandler = nil
    }

    override func tearDown() async throws {
        DownloadManager.current = nil
        DownloadManager.pendingBackgroundSessionCompletionHandler = nil
        delegate = nil
        try await super.tearDown()
    }

    // MARK: - Ordering A: a manager already exists when the handler arrives

    func test_deliversHandlerToLiveManager_whenIdentifierMatches() throws {
        let manager = DownloadManager()
        XCTAssertTrue(DownloadManager.current === manager,
                      "DownloadManager.init must register the live instance — the app delegate has no other way to find it")

        let counter = CallCounter()
        delegate.application(UIApplication.shared,
                             handleEventsForBackgroundURLSession: DownloadManager.backgroundSessionIdentifier,
                             completionHandler: counter.fire)

        XCTAssertEqual(counter.count, 0,
                       "the system handler must not be called until the session has finished delivering events")
        let stored = try XCTUnwrap(manager.backgroundSessionCompletionHandler,
                                   "handler was dropped — it never reached the live DownloadManager")
        stored()
        XCTAssertEqual(counter.count, 1)
    }

    // MARK: - Ordering B: the handler arrives before any manager exists

    /// The scenario the whole fix exists for. On a background relaunch iOS can call
    /// the app delegate before `YourPodsApp.init()` has built a `DownloadManager`;
    /// a design that assumed otherwise would be green in tests and dead in
    /// production.
    func test_parksHandler_andTheNextManagerClaimsIt_whenNoManagerExistsYet() throws {
        XCTAssertNil(DownloadManager.current, "precondition: no live manager")

        let counter = CallCounter()
        delegate.application(UIApplication.shared,
                             handleEventsForBackgroundURLSession: DownloadManager.backgroundSessionIdentifier,
                             completionHandler: counter.fire)

        XCTAssertNotNil(DownloadManager.pendingBackgroundSessionCompletionHandler,
                        "a handler arriving before YourPodsApp.init() built a DownloadManager was dropped")

        let manager = DownloadManager()
        XCTAssertNil(DownloadManager.pendingBackgroundSessionCompletionHandler,
                     "the parked handler must be claimed, not left behind for a second claimant to call twice")
        let stored = try XCTUnwrap(manager.backgroundSessionCompletionHandler,
                                   "the parked handler never reached the manager that recreated the session")
        XCTAssertEqual(counter.count, 0, "claiming must not call it early — events have not been delivered yet")
        stored()
        XCTAssertEqual(counter.count, 1)
    }

    // MARK: - Sessions we do not own

    /// "Ignore" must not mean "never call it": an uncalled handler leaks the
    /// system's background assertion just as badly as the bug being fixed. We own
    /// no events for a session we did not create, so we are done immediately.
    func test_completesImmediately_andTouchesNothing_forAnUnknownIdentifier() {
        let manager = DownloadManager()

        let counter = CallCounter()
        delegate.application(UIApplication.shared,
                             handleEventsForBackgroundURLSession: "com.yourpods.not-our-session",
                             completionHandler: counter.fire)

        XCTAssertEqual(counter.count, 1,
                       "an unowned session's handler must be completed immediately — never calling it leaves iOS holding a background assertion")
        XCTAssertNil(manager.backgroundSessionCompletionHandler,
                     "an unowned session must not occupy our session's handler slot")
        XCTAssertNil(DownloadManager.pendingBackgroundSessionCompletionHandler,
                     "an unowned session must not be parked for a future manager to call")
    }

    // MARK: - EDGE: two handlers before delivery

    func test_chainsHandlers_whenASecondArrivesBeforeDelivery() throws {
        let manager = DownloadManager()
        let first = CallCounter()
        let second = CallCounter()

        delegate.application(UIApplication.shared,
                             handleEventsForBackgroundURLSession: DownloadManager.backgroundSessionIdentifier,
                             completionHandler: first.fire)
        delegate.application(UIApplication.shared,
                             handleEventsForBackgroundURLSession: DownloadManager.backgroundSessionIdentifier,
                             completionHandler: second.fire)

        let stored = try XCTUnwrap(manager.backgroundSessionCompletionHandler)
        stored()
        XCTAssertEqual(first.count, 1, "the first handler was overwritten and dropped")
        XCTAssertEqual(second.count, 1)
    }

    // MARK: - Scenario: the handler actually gets back to iOS

    func test_sessionFinishedEvents_callsAndClearsTheStoredHandler() {
        let manager = DownloadManager()
        let counter = CallCounter()

        delegate.application(UIApplication.shared,
                             handleEventsForBackgroundURLSession: DownloadManager.backgroundSessionIdentifier,
                             completionHandler: counter.fire)
        manager.urlSessionDidFinishEvents(forBackgroundURLSession: URLSession.shared)

        XCTAssertEqual(counter.count, 1,
                       "the system handler never reached iOS — the handshake is still dead")
        XCTAssertNil(manager.backgroundSessionCompletionHandler,
                     "handler must be cleared so a later event cannot call it a second time")
    }

    // MARK: - Guard: the delegate is actually installed

    /// The bug this task fixes was not a wrong implementation — it was an
    /// implementation nothing called. Assert the wiring itself is present, because
    /// every behavioural test above passes just as happily with the adaptor
    /// deleted from `YourPodsApp`.
    func test_yourPodsApp_installsTheApplicationDelegateAdaptor() throws {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/<this file>.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        let file = repoRoot.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")

        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertGreaterThan(source.components(separatedBy: .newlines).count, 500,
                             "YourPodsApp.swift scanned as too few lines — the path is wrong, so this guard proves nothing")
        XCTAssertTrue(source.contains("@UIApplicationDelegateAdaptor(AppDelegate.self)"),
                      "YourPodsApp no longer installs AppDelegate — handleEventsForBackgroundURLSession will never be called and the handshake is dead again")
    }
}
