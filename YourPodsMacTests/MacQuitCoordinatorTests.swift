// YourPodsMacTests/MacQuitCoordinatorTests.swift
import XCTest
@testable import YourPods

/// Quit on the Mac: the saves first, then the pushes, capped, then exactly one
/// reply. Fakes only: nothing here saves or pushes for real.
@MainActor
final class MacQuitCoordinatorTests: XCTestCase {
    @MainActor private final class Recorder {
        var events: [String] = []
        var replies = 0
        var reasons: [MacQuitReplyReason] = []
        var pushFinished = false
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for: \(what)"); return }
            await Task.yield()
        }
    }

    func test_savesFirst_thenRepliesOnceThePushFinishes() async {
        let r = Recorder()
        let quit = MacQuitCoordinator(save: { r.events.append("save") },
                                      push: { r.events.append("push") },
                                      cap: .seconds(60),
                                      onReply: { r.reasons.append($0) })
        quit.run { r.events.append("reply"); r.replies += 1 }
        XCTAssertEqual(r.events, ["save"], "the save runs before run() returns")
        await waitUntil("the reply") { r.replies == 1 }
        XCTAssertEqual(r.events, ["save", "push", "reply"])
        XCTAssertEqual(r.reasons, [.pushFinished], "Quit says it replied because the push finished")
    }


    func test_asyncLocalReceiptFinishesBeforeNetworkCapCanReply() async {
        let r = Recorder()
        let (stream, release) = AsyncStream<Void>.makeStream()
        let quit = MacQuitCoordinator(save: { r.events.append("save") },
                                      push: { r.events.append("push") },
                                      flushLocalState: {
                                          r.events.append("flush-start")
                                          for await _ in stream {}
                                          r.events.append("flush-committed")
                                      },
                                      cap: .zero,
                                      onReply: { r.reasons.append($0) })
        quit.run { r.events.append("reply"); r.replies += 1 }
        XCTAssertEqual(r.events, ["save"])
        await waitUntil("the local flush to enter") { r.events.contains("flush-start") }
        XCTAssertTrue(r.events.contains("flush-start"), "Quit must await its local queue receipt")
        XCTAssertFalse(r.events.contains("push"), "network work follows durable local state")
        XCTAssertEqual(r.replies, 0, "the network cap cannot terminate a pending local flush")
        release.finish()
        await waitUntil("the reply after local commit") { r.replies == 1 }
        XCTAssertLessThan(r.events.firstIndex(of: "flush-committed") ?? Int.max,
                          r.events.firstIndex(of: "push") ?? -1)
        XCTAssertLessThan(r.events.firstIndex(of: "flush-committed") ?? Int.max,
                          r.events.firstIndex(of: "reply") ?? -1)
        XCTAssertEqual(r.replies, 1)
    }

    /// A pinned value: the two-second cap is the spec's, so a change to it is deliberate.
    func test_theCapDefaultsToTwoSeconds() {
        XCTAssertEqual(MacQuitCoordinator(save: {}, push: {}).cap, .seconds(2))
    }

    /// A slow or dead network delays Quit by the cap, never longer, and a push that
    /// finishes after the cap doesn't reply a second time.
    func test_EDGE_aStuckPush_repliesAtTheCap_andOnlyOnce() async {
        let r = Recorder()
        let (stream, release) = AsyncStream<Void>.makeStream()
        let quit = MacQuitCoordinator(save: {},
                                      push: { for await _ in stream {}; r.pushFinished = true },
                                      cap: .milliseconds(100),
                                      onReply: { r.reasons.append($0) })
        quit.run { r.replies += 1 }
        await waitUntil("the reply at the cap") { r.replies == 1 }
        XCTAssertFalse(r.pushFinished, "the reply waited for the push")
        XCTAssertEqual(r.reasons, [.cap], "Quit says it replied because the cap passed")
        release.finish()
        await waitUntil("the stuck push to finish") { r.pushFinished }
        XCTAssertEqual(r.replies, 1, "a push finishing after the cap replied again")
        XCTAssertEqual(r.reasons, [.cap], "a push finishing after the cap logged a second reply")
    }
}
