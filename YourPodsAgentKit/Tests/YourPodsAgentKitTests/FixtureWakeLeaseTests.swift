import Darwin
import Foundation
import Testing
@testable import YourPodsAgentKit

struct FixtureWakeLeaseTests {
    private let target = FixtureWakeLease.Target(executablePath: "/private/fixture", codeHash: "test-hash")

    @Test func electsOneOpenerAndAuthenticatesTheActiveRecord() throws {
        let path = "/tmp/yp-wake-" + UUID().uuidString
        defer { unlink(path) }
        let acquired = try FixtureWakeLease.acquire(path: path)
        let owner = try #require(acquired)
        defer { owner.release() }
        #expect(!FixtureWakeLease.isActive(path: path, target: target, now: 25) { _ in true })
        try owner.publish(target: target, now: 25, pid: getpid())
        let other = try FixtureWakeLease.acquire(path: path)
        defer { other?.release() }
        #expect(other == nil)
        #expect(FixtureWakeLease.isActive(path: path, target: target, now: 26) { $0 == getpid() })
        #expect(!FixtureWakeLease.isActive(path: path, target: target, now: 26) { _ in false })
        #expect(!FixtureWakeLease.isActive(path: path, target: target, now: 36) { _ in true })
        let wrongTarget = FixtureWakeLease.Target(executablePath: "/private/another-copy", codeHash: "test-hash")
        #expect(!FixtureWakeLease.isActive(path: path, target: wrongTarget, now: 26) { _ in true })

        owner.release()
        #expect(!FixtureWakeLease.isActive(path: path, target: target, now: 26) { _ in true })
        let newOwner = try FixtureWakeLease.acquire(path: path)
        #expect(newOwner != nil)
        newOwner?.release()
    }

    @Test func ignoresAbandonedRecordEvenBeforeItExpires() throws {
        let path = "/tmp/yp-wake-" + UUID().uuidString
        defer { unlink(path) }
        let owner = try FixtureWakeLease.acquire(path: path)
        let lease = try #require(owner)
        try lease.publish(target: target, now: 25, pid: getpid())
        let url = URL(fileURLWithPath: path)
        let abandonedRecord = try Data(contentsOf: url)
        lease.release()
        try abandonedRecord.write(to: url)
        #expect(!FixtureWakeLease.isActive(path: path, target: target, now: 26) { _ in true })
    }
}
