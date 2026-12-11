// YourPodsTests/MacUltraPollingWiringTests.swift
import XCTest

/// `MacUltraPollingTests` proves each hook over a bare scheduler, because a Mac test runs inside the real app
/// and must never touch its scheduler. Nothing there calls the delegate, so a function that is correct, tested
/// and never invoked would pass it (the repo has shipped that shape before). This reads the delegate's source
/// from the iOS side, which can read the repo, and fails when any of the three hooks is gone.
final class MacUltraPollingWiringTests: XCTestCase {

    private static let delegatePath = "YourPods/YourPods/Mac/MacAppDelegate.swift"

    /// The launch seed as `squeezedCode` renders the delegate's call: whitespace gone.
    private static let seed = "MacUltraPolling.appDidFinishLaunching(isActive:NSApp.isActive)"

    private static let pollingPath = "YourPods/YourPods/Mac/MacUltraPolling.swift"

    private func source(at path: String) throws -> String {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
    }

    private func delegateSource() throws -> String { try source(at: Self.delegatePath) }

    /// `function`'s code with comment lines and all whitespace dropped; nil when it is not in `source`.
    /// Reuses the guard helpers of `MainActorLibraryTraversalGuardTests` (brace-balanced body, comments out).
    private static func squeezedBody(of function: String, in source: String) -> String? {
        MainActorLibraryTraversalGuardTests.functionBody(named: function, in: source)
            .map(MainActorLibraryTraversalGuardTests.squeezedCode(of:))
    }

    func test_theDelegate_tellsTheSchedulerWhenTheAppBecomesActive() throws {
        let body = try XCTUnwrap(Self.squeezedBody(of: "applicationDidBecomeActive", in: try delegateSource()),
                                 "applicationDidBecomeActive is not in \(Self.delegatePath)")
        XCTAssertTrue(body.contains("MacUltraPolling.appDidBecomeActive()"),
                      "the Mac never tells the Ultra scheduler it is foreground, so polling stops after the first background")
    }

    func test_theDelegate_tellsTheSchedulerWhenTheAppResignsActive() throws {
        let body = try XCTUnwrap(Self.squeezedBody(of: "applicationDidResignActive", in: try delegateSource()),
                                 "applicationDidResignActive is not in \(Self.delegatePath)")
        XCTAssertTrue(body.contains("MacUltraPolling.appDidResignActive()"),
                      "the Mac never tells the Ultra scheduler it is background, so Ultra polls while another app is in front")
    }

    /// A Mac app launched hidden or in the background never sends an
    /// activation change, and `UltraRefreshScheduler.isForeground` defaults to `true`, so without a seed it would
    /// poll while another app is in front. The seed carries the current state, never a constant.
    func test_theDelegate_seedsTheSchedulerFromTheActiveStateAtLaunch() throws {
        let body = try XCTUnwrap(Self.squeezedBody(of: "applicationDidFinishLaunching", in: try delegateSource()),
                                 "applicationDidFinishLaunching is not in \(Self.delegatePath)")
        XCTAssertTrue(body.contains(Self.seed),
                      "a Mac app launched in the background starts with an Ultra scheduler that believes it is foreground")
    }

    /// A guard that fires logs. Without it, a build where `YourPodsApp.init` stopped attaching the
    /// scheduler (or attached it after the seed) makes Ultra never pause or resume on the Mac, with no trace.
    func test_theNoSchedulerGuard_logsBeforeItReturns() throws {
        let body = try XCTUnwrap(Self.squeezedBody(of: "apply", in: try source(at: Self.pollingPath)),
                                 "apply is not in \(Self.pollingPath)")
        XCTAssertTrue(Self.logsBeforeReturning(body),
                      "the guard on a missing Ultra scheduler returns silently, so a lost attachment leaves no trace")
    }

    /// True when the squeezed `body` has a `guard let scheduler` whose `else` block starts with a logger call.
    private static func logsBeforeReturning(_ body: String) -> Bool {
        body.range(of: #"guardletscheduler[^{]*else\{logger\.(debug|info|error)\("#, options: .regularExpression) != nil
    }

    // MARK: Positive controls

    func test_scanner_seesAHookAndItsAbsence() {
        let withHook = """
        func applicationDidResignActive(_ notification: Notification) {
            log(.didResignActive)
            MacUltraPolling.appDidResignActive()
        }
        """
        let withoutHook = "func applicationDidResignActive(_ notification: Notification) { log(.didResignActive) }"
        let onlyInAComment = """
        func applicationDidResignActive(_ notification: Notification) {
            // MacUltraPolling.appDidResignActive()
            log(.didResignActive)
        }
        """
        let other = "func applicationDidHide(_ notification: Notification) { MacUltraPolling.appDidResignActive() }\nfunc applicationDidResignActive(_ n: Notification) { log(.x) }"
        let hook = "MacUltraPolling.appDidResignActive()"
        XCTAssertEqual(Self.squeezedBody(of: "applicationDidResignActive", in: withHook)?.contains(hook), true)
        XCTAssertEqual(Self.squeezedBody(of: "applicationDidResignActive", in: withoutHook)?.contains(hook), false)
        XCTAssertEqual(Self.squeezedBody(of: "applicationDidResignActive", in: onlyInAComment)?.contains(hook), false)
        XCTAssertEqual(Self.squeezedBody(of: "applicationDidResignActive", in: other)?.contains(hook), false,
                       "a hook in another method is not this method's hook")
        XCTAssertNil(Self.squeezedBody(of: "applicationDidResignActive", in: "func other() {}"))
    }

    /// The seed's needle is the spaced-out call as the delegate writes it, and a constant is not the active state.
    func test_scanner_seesTheSeedAndNotAConstantInItsPlace() {
        let seeded = """
        func applicationDidFinishLaunching(_ notification: Notification) {
            MacBackgroundRefresh.shared.start()
            MacUltraPolling.appDidFinishLaunching(isActive: NSApp.isActive)
        }
        """
        let constant = "func applicationDidFinishLaunching(_ n: Notification) { MacUltraPolling.appDidFinishLaunching(isActive: true) }"
        XCTAssertEqual(Self.squeezedBody(of: "applicationDidFinishLaunching", in: seeded)?.contains(Self.seed), true)
        XCTAssertEqual(Self.squeezedBody(of: "applicationDidFinishLaunching", in: constant)?.contains(Self.seed), false)
    }

    func test_scanner_seesALoggedAndASilentNoSchedulerGuard() {
        let logged = """
        private static func apply(active: Bool, service: BackgroundRefreshService) {
            guard let scheduler = service.ultraScheduler else {
                logger.debug("no scheduler")
                return
            }
            scheduler.setForeground(active)
        }
        """
        let silent = "private static func apply(active: Bool) { guard let scheduler = service.ultraScheduler else { return }; scheduler.setForeground(active) }"
        let loggedInAComment = """
        private static func apply(active: Bool) {
            guard let scheduler = service.ultraScheduler else {
                // logger.debug("no scheduler")
                return
            }
        }
        """
        let loggedElsewhere = "private static func apply() { logger.debug(\"x\"); guard let scheduler = service.ultraScheduler else { return } }"
        for (name, source, expected) in [("logged", logged, true), ("silent", silent, false),
                                         ("comment only", loggedInAComment, false), ("logged elsewhere", loggedElsewhere, false)] {
            XCTAssertEqual(Self.squeezedBody(of: "apply", in: source).map(Self.logsBeforeReturning), expected, name)
        }
    }
}
