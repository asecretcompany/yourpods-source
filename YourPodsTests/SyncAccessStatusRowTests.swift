import XCTest
@testable import YourPods

@MainActor
final class SyncAccessStatusRowTests: XCTestCase {
    // MARK: - Title

    func test_title_table() {
        let cases: [(SyncAccessStatus, Bool, String)] = [
            (.includedWithPurchase, false, "Sync included with your purchase"),
            (.unlocked, false, "Sync unlocked"),
            (.includedWithPro, false, "Sync included with Pro"),
            (.includedWithAccount, false, "Sync included with your YourPods account"),
            (.locked, false, "Sync locked"),
            (.locked, true, "Sync is paused"),
            // EDGE: a locked YourPods account pauses even when the device is unlocked.
            (.unlocked, true, "Sync is paused"),
        ]
        for (status, paused, key) in cases {
            XCTAssertEqual(SyncAccessStatusRow.title(for: status, paused: paused).key, key, "\(status) paused=\(paused)")
        }
    }

    // MARK: - The button (subs-2)

    /// A device that already holds the unlock has nothing to buy, so the button sends the proof it holds instead of
    /// opening a sheet that would only flash and dismiss. Any other state keeps the sheet.
    func test_unlockAction_table() {
        let cases: [(syncUnlocked: Bool, accountLocked: Bool, expected: SyncAccessStatusRow.UnlockAction)] = [
            (true, true, .sendHeldProof),
            // EDGE: the device pause is not a server lock; there is no proof to send.
            (true, false, .showSheet),
            (false, true, .showSheet),
            (false, false, .showSheet),
        ]
        for c in cases {
            XCTAssertEqual(SyncAccessStatusRow.unlockAction(syncUnlocked: c.syncUnlocked, accountLocked: c.accountLocked),
                           c.expected, "unlocked=\(c.syncUnlocked) locked=\(c.accountLocked)")
        }
    }

    // MARK: - The Unlock Sync button

    func test_showsUnlockButton_table() {
        let cases: [(status: SyncAccessStatus, paused: Bool, shown: Bool)] = [
            (.locked, false, true),              // a Vault listener with sync locked can unlock from here
            (.locked, true, true),
            (.includedWithPurchase, true, true), // a paused YourPods account on an unlocked device: send the proof
            (.unlocked, true, true),             // EDGE: paused wins over the status line
            (.unlocked, false, false),
            (.includedWithPro, false, false),
            (.includedWithAccount, false, false),
        ]
        for c in cases {
            XCTAssertEqual(SyncAccessStatusRow.showsUnlockButton(status: c.status, paused: c.paused), c.shown,
                           "\(c.status) paused=\(c.paused)")
        }
    }

    /// The rule above is only worth something if the body asks it: the explanation stays under the paused state,
    /// and the Unlock Sync button follows `showsUnlockButton`.
    func test_theRowBody_gatesTheButtonOnShowsUnlockButton() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/SyncUnlock/SyncAccessStatusRow.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        let explanation = try XCTUnwrap(source.range(of: "Unlock sync to resume."))
        let gate = try XCTUnwrap(source.range(of: "if Self.showsUnlockButton(status: entitlements.status, paused: paused) {"))
        let button = try XCTUnwrap(source.range(of: "Button(\"Unlock Sync\")"))
        XCTAssertLessThan(explanation.lowerBound, gate.lowerBound, "the explanation stays with the paused state")
        XCTAssertLessThan(gate.lowerBound, button.lowerBound, "the button sits under the gate")
        XCTAssertEqual(source.components(separatedBy: "Button(\"Unlock Sync\")").count - 1, 1)
    }
}
