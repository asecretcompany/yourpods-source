import Darwin
import Foundation
import Testing
@testable import YourPodsAgentKit

struct AgentLaunchSnapshotFileTests {
    @Test func publishesAndEnforcesExistingPairingState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("launch")
        let file = AgentLaunchSnapshotFile(url: url)
        let profile = AgentProfileBinding(scope: "vault", incarnation: UUID())
        var policy = AgentAccessPolicy()
        policy.updateAuthority(profile: profile, macUnlocked: true)
        let enabled = policy.setEnabled(true)
        #expect(enabled)
        let pairA = try policy.pair(label: "A")
        let pairB = try policy.pair(label: "B")
        let a = try #require(pairA)
        let b = try #require(pairB)
        let wrongToken = AgentCredential(connectionID: a.connectionID, bearerToken: b.bearerToken)

        #expect(!file.permits(a, currentBuild: "build"))
        try file.publish(policy.launchSnapshot(build: "build"))
        let aInitiallyAllowed = file.permits(a, currentBuild: "build")
        #expect(aInitiallyAllowed)
        #expect(!file.permits(a, currentBuild: "stale"))
        #expect(!file.permits(wrongToken, currentBuild: "build"))
        #expect(!file.permits(nil, currentBuild: "build"))

        _ = policy.revoke(connectionID: a.connectionID)
        try file.publish(policy.launchSnapshot(build: "build"))
        #expect(!file.permits(a, currentBuild: "build"))
        let bAfterRevocation = file.permits(b, currentBuild: "build")
        #expect(bAfterRevocation)

        policy.updateAuthority(profile: profile, macUnlocked: false)
        try file.publish(policy.launchSnapshot(build: "build"))
        #expect(!file.permits(b, currentBuild: "build"))
        _ = policy.setEnabled(false)
        policy.updateAuthority(profile: profile, macUnlocked: true)
        try file.publish(policy.launchSnapshot(build: "build"))
        #expect(!file.permits(b, currentBuild: "build"))

        try file.withdraw()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func rejectsSymlinkAndPermissionsEvenWhenSnapshotIsValid() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("launch")
        let file = AgentLaunchSnapshotFile(url: url)
        var policy = AgentAccessPolicy()
        policy.updateAuthority(profile: .init(scope: "vault", incarnation: UUID()), macUnlocked: true)
        _ = policy.setEnabled(true)
        let pair = try policy.pair(label: "A")
        let credential = try #require(pair)
        try file.publish(policy.launchSnapshot(build: "current"))
        let admitted = file.permits(credential, currentBuild: "current")
        #expect(admitted)
        #expect(chmod(url.path, 0o644) == 0)
        #expect(!file.permits(credential, currentBuild: "current"))
        #expect(chmod(url.path, 0o600) == 0)

        let original = directory.appendingPathComponent("original")
        try FileManager.default.moveItem(at: url, to: original)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        #expect(!file.permits(credential, currentBuild: "current"))
    }
}
