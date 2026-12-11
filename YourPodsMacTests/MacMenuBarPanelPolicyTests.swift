import XCTest
@testable import YourPods

@MainActor final class MacMenuBarPanelPolicyTests: XCTestCase {
    func test_panelOriginDoesNotLeaveAStaleMarkerForMainWindowActivation() {
        for (opening, key, expected) in [(true, false, true), (false, true, true), (false, false, false)] {
            XCTAssertEqual(MacPanelActivationPolicy.isPanelOrigin(opening: opening, keyPanel: key), expected)
        }
        // Opening → deferred key panel → closed/invalidation → genuine main-window key.
        let sequence = [(true, false), (false, true), (false, false), (false, false)]
        XCTAssertEqual(sequence.map { MacPanelActivationPolicy.isPanelOrigin(opening: $0.0, keyPanel: $0.1) }, [true, true, false, false])
    }
    func test_panelRejectsIneligibleProfilesAndOrdinaryActivationKeepsItsPolicy() {
        for eligible in [false, true] {
            XCTAssertEqual(MacPanelActivationPolicy.route(panelOrigin: false, isRunningTests: false,
                eligible: eligible, pipelineInFlight: false, coalesced: false), .ordinary)
        }
        let cases: [(Bool, Bool, Bool, Bool, MacPanelActivationPolicy.Route)] = [
            (false, false, false, false, .none), // Vault / gPodder; full sync due is irrelevant.
            (false, true, false, false, .none),
            (true, false, false, false, .pull),
            (true, false, true, false, .none),
            (true, false, false, true, .none),
            (true, true, false, false, .none)]
        for (eligible, host, inFlight, coalesced, expected) in cases {
            XCTAssertEqual(MacPanelActivationPolicy.route(panelOrigin: true, isRunningTests: host,
                eligible: eligible, pipelineInFlight: inFlight, coalesced: coalesced), expected)
        }
    }
    func test_duplicateOpenAndDelegateRequestsStampBeforeOnePullAndCanReopen() async {
        let refocus = MacPanelRefocus(isRunningTests: false)
        var stamps = 0, pulls = 0
        let pulled = expectation(description: "one pull")
        refocus.request(eligible: true, pipelineInFlight: false, coalesced: false, stamp: { stamps += 1 }, pull: {
            XCTAssertEqual(stamps, 1)
            pulls += 1; pulled.fulfill()
        })
        refocus.request(eligible: true, pipelineInFlight: false, coalesced: false, stamp: { stamps += 1 }, pull: { XCTFail("duplicate delegate pull") })
        XCTAssertEqual(stamps, 1)
        await fulfillment(of: [pulled], timeout: 2)
        refocus.request(eligible: true, pipelineInFlight: false, coalesced: true, stamp: { stamps += 1 }, pull: { XCTFail("coalesced reopen") })
        XCTAssertEqual(pulls, 1); XCTAssertEqual(stamps, 1)
        refocus.stop()
        let reopened = expectation(description: "reopened")
        refocus.request(eligible: true, pipelineInFlight: false, coalesced: false, stamp: { stamps += 1 }, pull: { reopened.fulfill() })
        await fulfillment(of: [reopened], timeout: 2)
        XCTAssertEqual(stamps, 2)
        refocus.stop()
    }
    func test_hostAndIneligibleRequestsDoNotStampOrPull() {
        for (host, eligible) in [(true, true), (false, false)] {
            let refocus = MacPanelRefocus(isRunningTests: host)
            refocus.request(eligible: eligible, pipelineInFlight: false, coalesced: false,
                stamp: { XCTFail("stamped") }, pull: { XCTFail("pulled") })
            refocus.stop()
        }
    }
}
