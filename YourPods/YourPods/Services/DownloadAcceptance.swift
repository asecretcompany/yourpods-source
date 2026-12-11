import Foundation

/// The local discovery that requested a download. Never part of the sync wire shape.
struct DownloadDiscoveryOrigin: Codable, Sendable, Equatable {
    let ownerKey: String
    let eventID: UUID
}

/// Credential-free request authority, persisted atomically with its transfer owner.
/// Authentication is resolved again from the original feed when a protected request can run.
struct DownloadAcceptancePayload: Codable, Sendable, Equatable {
    enum Waiting: String, Codable, Sendable { case none, wifi, credentials }
    var version = 1
    let context: DownloadTaskSourceContext
    let download: DownloadRecord
    let requestURL: URL
    let requiresCredentials: Bool
    let waiting: Waiting
    let origin: DownloadDiscoveryOrigin?

    func validate() throws {
        guard version == 1, !context.guid.isEmpty, context.transferID != nil,
              context.guid == download.guid,
              let original = context.originalAudioURL, original == download.audioUrl,
              (context.podcastURL ?? "") == download.podcastUrl,
              Self.isCredentialFreeHTTPURL(original),
              Self.isCredentialFreeHTTPURL(requestURL.absoluteString),
              context.podcastURL.map({ $0.isEmpty || Self.isCredentialFreeHTTPURL($0) }) ?? true,
              !download.isPaused, download.failure == nil,
              origin.map({ !$0.ownerKey.isEmpty }) ?? true,
              waiting != .wifi || (requiresCredentials && !download.cellularAllowed),
              waiting != .credentials || requiresCredentials else {
            throw DownloadAcceptanceError.invalidRequest
        }
        // requestURL is the effective URL captured at acceptance. Do not recompute it while
        // decoding: tracker patterns may change in a later app version, while this intent stays exact.
    }

    /// The listener's Download Now control changes only network permission, never source or origin.
    func permittingCellular() -> DownloadAcceptancePayload {
        var record = download
        record.cellularAllowed = true
        return DownloadAcceptancePayload(context: context, download: record, requestURL: requestURL,
            requiresCredentials: requiresCredentials, waiting: waiting == .wifi ? .none : waiting, origin: origin)
    }

    private static func isCredentialFreeHTTPURL(_ value: String) -> Bool {
        guard let url = URL(string: value), url.scheme == "https" || url.scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }
}

/// Proof of the exact accepted request, not merely an allocated transfer generation.
struct DownloadRequestReceipt: Codable, Sendable, Equatable {
    let generation: UInt64
    let payload: DownloadAcceptancePayload
}

/// Startup recovers either owed work or its durable terminal display state from the same authority.
struct DownloadRequestRecoveryState: Sendable, Equatable {
    let receipt: DownloadRequestReceipt
    let settledRecord: DownloadRecord?
}

enum DownloadAcceptance: Sendable, Equatable {
    case alreadyCompleted(DownloadSourceIdentity)
    case accepted(DownloadRequestReceipt)
}

enum DownloadAcceptanceError: Error { case unavailable, invalidRequest, conflictingRequest }

extension DownloadSourceMetadataStore {
    /// The injected await precedes the atomic owner write. Compare captured authority again afterward:
    /// a cancellation, explicit retirement or newer acceptance wins while this actor is reentrant.
    func acceptRequest(_ payload: DownloadAcceptancePayload) async throws -> DownloadRequestReceipt {
        try Task.checkCancellation()
        try payload.validate()
        let previousOwner = try completedRecovery.acceptanceOwnerSnapshot(guid: payload.context.guid)
        try await acceptanceWillCommit?(payload)
        try Task.checkCancellation()
        return try completedRecovery.acceptRequest(payload, expectedOwner: previousOwner)
    }

    func requestRecoveryStates() throws -> [DownloadRequestRecoveryState] {
        try Task.checkCancellation()
        return try completedRecovery.requestRecoveryStates()
    }

    func requestRecoveryState(guid: String) throws -> DownloadRequestRecoveryState? {
        try Task.checkCancellation()
        return try completedRecovery.requestRecoveryState(guid: guid)
    }

    func permitCellularForAcceptedRequest(_ receipt: DownloadRequestReceipt) throws -> DownloadRequestReceipt {
        try Task.checkCancellation()
        return try completedRecovery.permitCellularForAcceptedRequest(receipt)
    }

    func settleAcceptedRequest(_ receipt: DownloadRequestReceipt, record: DownloadRecord) async throws -> DownloadRecord? {
        try Task.checkCancellation()
        try await settlementWillCommit?(receipt)
        try Task.checkCancellation()
        return try completedRecovery.settleAcceptedRequest(receipt, record: record)
    }

    func acceptedRequest(guid: String) throws -> DownloadRequestReceipt? {
        try Task.checkCancellation()
        return try completedRecovery.acceptedRequest(guid: guid)
    }
}
