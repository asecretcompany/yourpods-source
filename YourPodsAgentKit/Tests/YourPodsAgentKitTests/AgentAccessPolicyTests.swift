import Foundation
import Testing
@testable import YourPodsAgentKit

struct AgentAccessPolicyTests {
    private let vault = AgentProfileBinding(scope: "vault", incarnation: UUID())
    private let deadline = ContinuousClock.now + .seconds(60)
    private let other = AgentProfileBinding(scope: "other", incarnation: UUID())

    private func enabledPolicy() -> AgentAccessPolicy {
        var policy = AgentAccessPolicy()
        policy.updateAuthority(profile: vault, macUnlocked: true)
        _ = policy.setEnabled(true)
        return policy
    }

    @Test func switchStartsOffAndLockedOwnerCannotEnableOrPair() throws {
        var policy = AgentAccessPolicy()
        policy.updateAuthority(profile: vault, macUnlocked: false)
        let enabledWhileLocked = policy.setEnabled(true)
        #expect(!enabledWhileLocked)
        let pairedWhileLocked = try policy.pair(label: "Local")
        #expect(pairedWhileLocked == nil)
        policy.updateAuthority(profile: vault, macUnlocked: true)
        let pairedWhileOff = try policy.pair(label: "Local")
        #expect(pairedWhileOff == nil)
        let enabledAfterUnlock = policy.setEnabled(true)
        #expect(enabledAfterUnlock)
        let pairedAfterEnable = try policy.pair(label: "Local")
        #expect(pairedAfterEnable != nil)
    }

    @Test func missingMalformedWrongAndCrossConnectionTokensDeny() throws {
        var policy = enabledPolicy()
        let firstCandidate = try policy.pair(label: "First")
        let first = try #require(firstCandidate)
        let secondCandidate = try policy.pair(label: "Second")
        let second = try #require(secondCandidate)
        for forged in [nil, AgentCredential(connectionID: first.connectionID, bearerToken: ""),
                       AgentCredential(connectionID: first.connectionID, bearerToken: first.bearerToken + "="),
                       AgentCredential(connectionID: first.connectionID, bearerToken: second.bearerToken)] {
            #expect(policy.authorize(forged, requiring: .readLibrary, deadline: deadline) == nil)
            #expect(!policy.launchSnapshot(build: "build").permits(forged, currentBuild: "build"))
        }
        #expect(policy.authorize(first, requiring: .readLibrary, deadline: deadline) != nil)
    }

    @Test func grantsAreIndependentAndReadIsMandatory() throws {
        var policy = enabledPolicy()
        let credentialCandidate = try policy.pair(label: "Client")
        let credential = try #require(credentialCandidate)
        let id = credential.connectionID
        #expect(policy.authorize(credential, requiring: .editUpNext, deadline: deadline) == nil)
        #expect(policy.authorize(credential, requiring: .controlPlayback, deadline: deadline) == nil)
        let readRemoved = policy.setGrant(.readLibrary, enabled: false, connectionID: id)
        #expect(!readRemoved)
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) != nil)
        let queueGranted = policy.setGrant(.editUpNext, enabled: true, connectionID: id)
        #expect(queueGranted)
        let queue = try #require(policy.authorize(credential, requiring: .editUpNext, deadline: deadline))
        #expect(policy.authorize(credential, requiring: .controlPlayback, deadline: deadline) == nil)
        let playGranted = policy.setGrant(.controlPlayback, enabled: true, connectionID: id)
        #expect(playGranted)
        let queueRemoved = policy.setGrant(.editUpNext, enabled: false, connectionID: id)
        #expect(queueRemoved)
        #expect(!policy.isCurrent(queue))
        #expect(policy.authorize(credential, requiring: .editUpNext, deadline: deadline) == nil)
        #expect(policy.authorize(credential, requiring: .controlPlayback, deadline: deadline) != nil)
    }

    @Test func revokeBetweenDiscoveryAndCallDoesNotInvalidateOtherConnections() throws {
        var policy = enabledPolicy()
        let firstCandidate = try policy.pair(label: "First")
        let first = try #require(firstCandidate)
        let secondCandidate = try policy.pair(label: "Second")
        let second = try #require(secondCandidate)
        let discovery = try #require(policy.authorize(first, requiring: .readLibrary, deadline: deadline))
        let independent = try #require(policy.authorize(second, requiring: .readLibrary, deadline: deadline))
        let revokedFirst = policy.revoke(connectionID: first.connectionID)
        #expect(revokedFirst)
        #expect(!policy.isCurrent(discovery))
        #expect(policy.isCurrent(independent))
        #expect(policy.authorize(first, requiring: .readLibrary, deadline: deadline) == nil)
        #expect(!policy.launchSnapshot(build: "build").permits(first, currentBuild: "build"))
        #expect(policy.launchSnapshot(build: "build").permits(second, currentBuild: "build"))
    }

    @Test func disableAndMacExtrasLossInvalidateInFlightEpochEvenIfAccessReturns() throws {
        var policy = enabledPolicy()
        let credentialCandidate = try policy.pair(label: "Client")
        let credential = try #require(credentialCandidate)
        let preDisable = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        let disabled = policy.setEnabled(false)
        #expect(disabled)
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) == nil)
        #expect(!policy.launchSnapshot(build: "build").permits(credential, currentBuild: "build"))
        let reenabled = policy.setEnabled(true)
        #expect(reenabled)
        #expect(!policy.isCurrent(preDisable))
        let preLoss = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        policy.updateAuthority(profile: vault, macUnlocked: false)
        #expect(!policy.isCurrent(preLoss))
        #expect(!policy.launchSnapshot(build: "build").permits(credential, currentBuild: "build"))
        policy.updateAuthority(profile: vault, macUnlocked: true)
        #expect(!policy.isCurrent(preLoss))
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) != nil)
    }

    @Test func profileSwitchAndRecreationInvalidateLeasesAndRequireNewPairing() throws {
        var policy = enabledPolicy()
        let credentialCandidate = try policy.pair(label: "Vault client")
        let credential = try #require(credentialCandidate)
        let beforeSwitch = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        policy.updateAuthority(profile: other, macUnlocked: true)
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) == nil)
        #expect(!policy.launchSnapshot(build: "build").permits(credential, currentBuild: "build"))
        policy.updateAuthority(profile: vault, macUnlocked: true)
        #expect(!policy.isCurrent(beforeSwitch))
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) != nil)
        policy.updateAuthority(profile: AgentProfileBinding(scope: vault.scope, incarnation: UUID()), macUnlocked: true)
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) == nil)
        #expect(!policy.launchSnapshot(build: "build").permits(credential, currentBuild: "build"))
    }

    @Test func alreadyReturnedProfileStillInvalidatesWhenTheAppObservedAnInterveningGeneration() throws {
        var policy = enabledPolicy()
        policy.updateAuthority(profile: vault, macUnlocked: true, profileGeneration: 10)
        let candidate = try policy.pair(label: "Vault client")
        let credential = try #require(candidate)
        let epoch = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        policy.updateAuthority(profile: vault, macUnlocked: true, profileGeneration: 12)
        #expect(!policy.isCurrent(epoch))
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) != nil)
    }

    @Test func coalescedMacEntitlementRevisionInvalidatesReadAndMutationEpochs() throws {
        var policy = enabledPolicy()
        policy.updateAuthority(profile: vault, macUnlocked: true, macUnlockRevision: 1)
        let candidate = try policy.pair(label: "Vault client")
        let credential = try #require(candidate)
        let granted = policy.setGrant(.controlPlayback, enabled: true, connectionID: credential.connectionID)
        #expect(granted)
        let read = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        let mutation = try #require(policy.authorize(credential, requiring: .controlPlayback, deadline: deadline))
        policy.updateAuthority(profile: vault, macUnlocked: true, macUnlockRevision: 3)
        #expect(!policy.isCurrent(read))
        #expect(!policy.isCurrent(mutation))
        #expect(policy.authorize(credential, requiring: .controlPlayback, deadline: deadline) != nil)
    }

    @Test func authorizationSessionIsStableForRequestsAndRotatesAfterGrantChange() throws {
        var policy = enabledPolicy()
        let candidate = try policy.pair(label: "Client")
        let credential = try #require(candidate)
        let before = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        let repeatRead = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: deadline))
        #expect(before.session == repeatRead.session)
        let granted = policy.setGrant(.editUpNext, enabled: true, connectionID: credential.connectionID)
        #expect(granted)
        let after = try #require(policy.authorize(credential, requiring: .editUpNext, deadline: deadline))
        #expect(after.session != before.session)
    }

    @Test func renewalRotatesBearerAndInvalidatesPreviousEpoch() throws {
        var policy = enabledPolicy()
        let initialCandidate = try policy.pair(label: "Client")
        let initial = try #require(initialCandidate)
        let oldEpoch = try #require(policy.authorize(initial, requiring: .readLibrary, deadline: deadline))
        let renewedCandidate = try policy.renew(connectionID: initial.connectionID)
        let renewed = try #require(renewedCandidate)
        #expect(renewed.connectionID == initial.connectionID)
        #expect(initial.bearerToken != renewed.bearerToken)
        #expect(!policy.isCurrent(oldEpoch))
        #expect(policy.authorize(initial, requiring: .readLibrary, deadline: deadline) == nil)
        #expect(policy.authorize(renewed, requiring: .readLibrary, deadline: deadline) != nil)
    }

    @Test func malformedPublishedLaunchStateCannotAuthorizeAValidRow() throws {
        var policy = enabledPolicy()
        let candidate = try policy.pair(label: "Client")
        let credential = try #require(candidate)
        let encoded = try JSONEncoder().encode(policy.launchSnapshot(build: "build"))
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let entries = try #require(object["entries"] as? [[String: Any]])
        var corrupt = try #require(entries.first)
        corrupt["id"] = UUID().uuidString
        corrupt["verifier"] = Data([0, 1, 2]).base64EncodedString()
        object["entries"] = entries + [corrupt]
        let bytes = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(AgentLaunchSnapshot.self, from: bytes)
        }
        #expect(policy.launchSnapshot(build: "build").permits(credential, currentBuild: "build"))
    }

    @Test func rejectsInvalidNamesAndRepeatedOrTruncatedRandomness() throws {
        var policy = AgentAccessPolicy(randomBytes: { Data(repeating: 1, count: 32) })
        policy.updateAuthority(profile: vault, macUnlocked: true)
        _ = policy.setEnabled(true)
        let blank = try policy.pair(label: " ")
        let oversized = try policy.pair(label: String(repeating: "é", count: 65))
        let embeddedLineBreak = try policy.pair(label: "client\nname")
        #expect(blank == nil)
        #expect(oversized == nil)
        #expect(embeddedLineBreak == nil)
        let candidate = try policy.pair(label: "  valid  ")
        let credential = try #require(candidate)
        #expect(policy.state.connections.map(\.label) == ["valid"])
        #expect(throws: AgentCredentialError.secretDidNotRotate) {
            _ = try policy.renew(connectionID: credential.connectionID)
        }
        #expect(policy.authorize(credential, requiring: .readLibrary, deadline: deadline) != nil)

        var short = AgentAccessPolicy(randomBytes: { Data(repeating: 1, count: 31) })
        short.updateAuthority(profile: vault, macUnlocked: true)
        _ = short.setEnabled(true)
        #expect(throws: AgentCredentialError.randomnessUnavailable) {
            _ = try short.pair(label: "valid")
        }
        #expect(short.state.connections.isEmpty)
    }

    @Test func stateAndLaunchSnapshotEncodeVerifiersOnlyAndExpireEpochs() throws {
        var policy = enabledPolicy()
        let credentialCandidate = try policy.pair(label: "App-only label")
        let credential = try #require(credentialCandidate)
        let now = ContinuousClock.now
        let request = try #require(policy.authorize(credential, requiring: .readLibrary, deadline: now + .seconds(60), now: now))
        #expect(policy.isCurrent(request, now: now))
        #expect(!policy.isCurrent(request, now: now + .seconds(61)))
        let stateBytes = try JSONEncoder().encode(policy.state)
        let launchBytes = try JSONEncoder().encode(policy.launchSnapshot(build: "build"))
        for bytes in [stateBytes, launchBytes] {
            #expect(!String(decoding: bytes, as: UTF8.self).contains(credential.bearerToken))
        }
        #expect(!String(decoding: launchBytes, as: UTF8.self).contains("App-only label"))
        let launch = try JSONDecoder().decode(AgentLaunchSnapshot.self, from: launchBytes)
        #expect(launch.permits(credential, currentBuild: "build"))
        #expect(!launch.permits(credential, currentBuild: "old"))
        var relaunched = AgentAccessPolicy(state: try JSONDecoder().decode(AgentAccessState.self, from: stateBytes))
        #expect(relaunched.authorize(credential, requiring: .readLibrary, deadline: deadline) == nil)
        relaunched.updateAuthority(profile: vault, macUnlocked: true)
        #expect(relaunched.authorize(credential, requiring: .readLibrary, deadline: deadline) != nil)
        #expect(!relaunched.isCurrent(request, now: now))
    }
}
