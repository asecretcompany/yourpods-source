import Foundation

/// A process-local lifetime for one persisted discovery owner. The event's owner is never relabelled.
struct EpisodeDiscoveryLease: Sendable, Equatable {
    let ownerKey: String
    let generation: UInt64
}

/// One factory run carries the binding it started with through feed fetch,
/// commit and action recovery. Direct callers capture their own lifetime.
enum EpisodeDiscoveryRunScope {
    @TaskLocal static var lease: EpisodeDiscoveryLease?
}

/// Serializes binding publication with entered discovery commits, not with unbounded network work.
@MainActor
final class EpisodeDiscoveryCoordinator {
    private struct Commit {
        let resources: [EpisodeDiscoveryTarget]?
        let cancel: @MainActor () -> Void
        let finish: @MainActor () async -> Void
    }
    private struct SuppressionScope {
        let lease: EpisodeDiscoveryLease
        let resources: [EpisodeDiscoveryTarget]
    }

    private var hasEstablishedBinding = false
    private var generation: UInt64 = 0
    private var activeLease: EpisodeDiscoveryLease?
    #if os(macOS)
    var onMacAgentBindingChange: (@MainActor () -> Void)?
    #endif
    private var publicationID: UUID?
    private var commits: [UUID: Commit] = [:]
    private var suppressions: [UUID: SuppressionScope] = [:]
    private var preparation: (id: UUID, task: Task<Void, Error>)?

    #if DEBUG
    /// Observes request entry before any wait; tests use it instead of scheduling guesses.
    var publicationRequested: ((String?) -> Void)?
    var suppressionRequested: (([EpisodeDiscoveryTarget]) -> Void)?
    #endif

    func capture(ownerKey: String?) -> EpisodeDiscoveryLease? {
        guard let ownerKey else { return nil }
        // Initial composition may capture its installed binding once. After retirement, only an
        // explicit successful publication may reopen admission, even if the visible ID is still A.
        if !hasEstablishedBinding {
            hasEstablishedBinding = true
            activeLease = nextLease(ownerKey: ownerKey)
        }
        guard activeLease?.ownerKey == ownerKey else { return nil }
        return activeLease
    }

    func isCurrent(_ lease: EpisodeDiscoveryLease) -> Bool { activeLease == lease }

    func withCommit<T: Sendable>(
        _ lease: EpisodeDiscoveryLease,
        resources: [EpisodeDiscoveryTarget]? = nil,
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard isCurrent(lease), !isSuppressed(resources) else { throw CancellationError() }
        let id = UUID()
        let child = Task { @MainActor in
            try Task.checkCancellation()
            guard self.isCurrent(lease), !self.isSuppressed(resources) else { throw CancellationError() }
            let value = try await operation()
            try Task.checkCancellation()
            guard self.isCurrent(lease), !self.isSuppressed(resources) else { throw CancellationError() }
            return value
        }
        // Registration and retirement both run on MainActor. Publication cannot miss a child
        // between its admission check and registration, including before the child starts running.
        commits[id] = Commit(resources: resources, cancel: { child.cancel() }, finish: { _ = await child.result })
        defer { commits.removeValue(forKey: id) }
        let value = try await withTaskCancellationHandler {
            try await child.value
        } onCancel: {
            child.cancel()
        }
        // The child may finish before this caller resumes, allowing a waiting publication to win.
        try Task.checkCancellation()
        guard isCurrent(lease) else { throw CancellationError() }
        return value
    }

    /// Close admission for the exact listener sources, then cancel and join only entered effects
    /// that overlap them. The block is installed before the first await, so a new matching effect
    /// cannot enter between the join and the guarded listener commit.
    func withSuppression<T: Sendable>(
        _ lease: EpisodeDiscoveryLease,
        resources: [EpisodeDiscoveryTarget],
        operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard isCurrent(lease), !resources.isEmpty else { throw CancellationError() }
        let id = UUID()
        suppressions[id] = SuppressionScope(lease: lease, resources: resources)
        defer { suppressions.removeValue(forKey: id) }
        #if DEBUG
        suppressionRequested?(resources)
        #endif
        let entered = commits.values.filter { commit in
            guard let effects = commit.resources else { return false }
            return resourcesOverlap(resources, effects)
        }
        for commit in entered { commit.cancel() }
        for commit in entered { await commit.finish() }
        try Task.checkCancellation()
        guard isCurrent(lease) else { throw CancellationError() }
        return try await withCommit(lease, operation: operation)
    }

    private func isSuppressed(_ resources: [EpisodeDiscoveryTarget]?) -> Bool {
        guard let resources else { return false }
        return suppressions.values.contains { scope in
            scope.lease == activeLease && resourcesOverlap(resources, scope.resources)
        }
    }

    private func resourcesOverlap(_ lhs: [EpisodeDiscoveryTarget], _ rhs: [EpisodeDiscoveryTarget]) -> Bool {
        lhs.contains { left in rhs.contains { right in resourcesOverlap(left, right) } }
    }

    private func resourcesOverlap(_ lhs: EpisodeDiscoveryTarget, _ rhs: EpisodeDiscoveryTarget) -> Bool {
        guard lhs.feedURL == rhs.feedURL else { return false }
        // Empty GUID is the explicit feed-wide wildcard used by unsubscribe.
        if lhs.episodeGUID.isEmpty || rhs.episodeGUID.isEmpty { return true }
        guard lhs.episodeGUID == rhs.episodeGUID else { return false }
        // A missing audio URL means the exact episode identity is known, but its source is not.
        guard let leftAudio = lhs.audioURL, let rightAudio = rhs.audioURL else { return true }
        return leftAudio == rightAudio
    }

    /// - Parameter restoringLeaseOnRefusal: off for every caller but the library move. When on, a publication with no
    ///   `prepare` that fails after closing the old owner's lease (its closure refuses, or it is cancelled while it waits)
    ///   and is still the current request puts that same lease back before rethrowing, so the old owner runs on as if
    ///   nothing was asked. A superseded one restores nothing: the newer publication owns admission. The caller promises
    ///   its closure writes nothing before it throws.
    @discardableResult
    func publish(to ownerKey: String?, prepare: (@MainActor () async throws -> Void)? = nil,
                 restoringLeaseOnRefusal: Bool = false,
                 publication: @MainActor () throws -> Void) async throws -> EpisodeDiscoveryLease? {
        try Task.checkCancellation()
        let requestID = UUID()
        publicationID = requestID
        let retainedLease = activeLease
        let sameBinding = retainedLease != nil && retainedLease?.ownerKey == ownerKey
        let previousPreparation = preparation?.task
        previousPreparation?.cancel()
        let wasEstablished = hasEstablishedBinding
        if !sameBinding {
            hasEstablishedBinding = true
            activeLease = nil
            #if os(macOS)
            onMacAgentBindingChange?()
            #endif
        }
        do {
            return try await publishAfterClosing(to: ownerKey, requestID: requestID, retainedLease: retainedLease,
                                                 sameBinding: sameBinding, previousPreparation: previousPreparation,
                                                 prepare: prepare, publication: publication)
        } catch {
            if restoringLeaseOnRefusal, !sameBinding, prepare == nil, publicationID == requestID {
                activeLease = retainedLease
                hasEstablishedBinding = wasEstablished
                // The close above told the Mac agent the binding was gone; tell it the same lease is back, or Local Agent
                // Access stays withdrawn until a relaunch. Once per restore: this branch runs only when the close fired.
                #if os(macOS)
                onMacAgentBindingChange?()
                #endif
            }
            throw error
        }
    }

    private func publishAfterClosing(to ownerKey: String?, requestID: UUID, retainedLease: EpisodeDiscoveryLease?,
                                     sameBinding: Bool, previousPreparation: Task<Void, Error>?,
                                     prepare: (@MainActor () async throws -> Void)?,
                                     publication: @MainActor () throws -> Void) async throws -> EpisodeDiscoveryLease? {
        let entered = sameBinding ? [] : Array(commits.values)
        for commit in entered { commit.cancel() }
        #if DEBUG
        publicationRequested?(ownerKey)
        #endif
        // Even an A-to-A reconnect must join a superseded inactive-owner retirement. Its ID alone
        // does not tell us whether an old local writer is still between its read and guarded save.
        for commit in entered { await commit.finish() }
        if let previousPreparation { _ = await previousPreparation.result }
        try Task.checkCancellation()
        guard publicationID == requestID else { throw CancellationError() }

        if let prepare {
            let child = Task { @MainActor in
                try Task.checkCancellation()
                try await prepare()
                try Task.checkCancellation()
            }
            preparation = (requestID, child)
            defer {
                if preparation?.id == requestID { preparation = nil }
            }
            try await withTaskCancellationHandler {
                try await child.value
            } onCancel: {
                child.cancel()
            }
        }
        try Task.checkCancellation()
        guard publicationID == requestID else { throw CancellationError() }
        let next: EpisodeDiscoveryLease?
        if sameBinding {
            next = retainedLease
        } else if let ownerKey {
            guard let lease = nextLease(ownerKey: ownerKey) else { throw CancellationError() }
            next = lease
        } else {
            next = nil
        }
        // Preparation may have committed pending-only metadata before cancellation. Defaults are
        // still old on failure; this is intentionally not a transaction spanning the two stores.
        try publication()
        activeLease = next
        #if os(macOS)
        if !sameBinding { onMacAgentBindingChange?() }
        #endif
        return next
    }

    private func nextLease(ownerKey: String) -> EpisodeDiscoveryLease? {
        guard generation < UInt64.max else { return nil }
        generation += 1
        return EpisodeDiscoveryLease(ownerKey: ownerKey, generation: generation)
    }
}
