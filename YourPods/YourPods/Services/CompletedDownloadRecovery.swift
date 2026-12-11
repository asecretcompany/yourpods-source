import Foundation
import CryptoKit

/// A complete transfer's original, credential-free intent and its retained payload.
struct CompletedDownloadRecoveryRecord: Codable, Sendable {
    var version = 1
    let transferID: UUID
    let generation: UInt64
    let context: DownloadTaskSourceContext
    let download: DownloadRecord
    let responseStatus: Int?
    let requestURL: URL
    var payloadName = "payload"
    var automaticRetryExhausted = false
    var transaction: Transaction?
    /// The installed file's extension, from `DownloadFileExtension`. Nil in records written by older builds, which
    /// keep their URL-derived name (launch reconciliation recomputes and compares it).
    var fileExtension: String?

    struct Transaction: Codable, Sendable {
        let oldFilename: String?
        let oldSource: DownloadSourceIdentity?
        let installedSource: DownloadSourceIdentity?
        var committed = false
    }

    var destinationName: String {
        // This reserved namespace is never eligible for GUID-by-filename legacy adoption.
        "_transfer-\(CompletedDownloadRecovery.key(context.guid))-\(transferID.uuidString.lowercased()).\(fileExtension ?? (requestURL.pathExtension.isEmpty ? "mp3" : requestURL.pathExtension))"
    }
}

/// The extension a finished download is installed under. A URL path such as `dl.php` or `episode.json` says
/// nothing about the audio, and a `.json` name is refused by the store as bookkeeping.
enum DownloadFileExtension {
    private static let audio: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "mp4", "m4v", "mov", "ogg", "oga", "opus", "flac", "wav", "aif", "aiff", "caf",
    ]
    private static let byMIMEType: [String: String] = [
        "audio/mpeg": "mp3", "audio/mp3": "mp3",
        "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/m4a": "m4a",
        "audio/aac": "aac", "audio/x-aac": "aac", "audio/ogg": "ogg", "audio/opus": "opus", "audio/flac": "flac",
        "audio/wav": "wav", "audio/x-wav": "wav",
        "video/mp4": "mp4", "video/x-m4v": "m4v", "video/quicktime": "mov",
    ]

    /// The URL's own extension when it names audio, else the response's MIME type, else `mp3`.
    static func audio(requestURL: URL, mimeType: String?) -> String {
        let pathExtension = requestURL.pathExtension.lowercased()
        if audio.contains(pathExtension) { return pathExtension }
        if let mimeType, let mapped = byMIMEType[mimeType.lowercased()] { return mapped }
        return "mp3"
    }
}

/// Synchronous ownership handoff is required while URLSession's temporary URL is alive.
/// All other work runs on DownloadSourceMetadataStore, except bounded cancellation invalidation.
// Concurrency-safety: the lock serializes every owner/unit read and mutation, including delegate handoff.
final class CompletedDownloadRecovery: @unchecked Sendable {
    enum Phase: Sendable, Equatable {
        case recordWritten, payloadMoved, published, retiring
        case acceptedSettlementRead, acceptedSettlementWrite
    }
    typealias Hook = @Sendable (Phase) throws -> Void
    private struct Owner: Codable {
        let generation: UInt64
        let transferID: UUID?
        let acceptedRequest: DownloadAcceptancePayload?
        let settledRequestRecord: DownloadRecord?
        let invalidAcceptedRequest: Bool

        private enum CodingKeys: String, CodingKey { case generation, transferID, acceptedRequest, settledRequestRecord }

        init(generation: UInt64, transferID: UUID?, acceptedRequest: DownloadAcceptancePayload? = nil,
             settledRequestRecord: DownloadRecord? = nil) {
            self.generation = generation
            self.transferID = transferID
            self.acceptedRequest = acceptedRequest
            self.settledRequestRecord = settledRequestRecord
            invalidAcceptedRequest = false
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            generation = try values.decode(UInt64.self, forKey: .generation)
            transferID = try values.decodeIfPresent(UUID.self, forKey: .transferID)
            // An optional request from a future/corrupt writer cannot revoke otherwise valid
            // completed-byte authority. It also cannot authorize request acceptance/replay.
            do {
                let request = try values.contains(.acceptedRequest)
                    ? values.decode(DownloadAcceptancePayload.self, forKey: .acceptedRequest) : nil
                if let request {
                    try request.validate()
                    guard request.context.transferID == transferID, generation > 0 else {
                        throw DownloadAcceptanceError.invalidRequest
                    }
                }
                let settled = try values.contains(.settledRequestRecord)
                    ? values.decode(DownloadRecord.self, forKey: .settledRequestRecord) : nil
                if let settled {
                    guard let request, Self.matchesSource(settled, request) else {
                        throw DownloadAcceptanceError.invalidRequest
                    }
                }
                acceptedRequest = request
                settledRequestRecord = settled
                invalidAcceptedRequest = false
            } catch {
                acceptedRequest = nil
                settledRequestRecord = nil
                invalidAcceptedRequest = true
            }
        }

        func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(generation, forKey: .generation)
            try values.encodeIfPresent(transferID, forKey: .transferID)
            try values.encodeIfPresent(acceptedRequest, forKey: .acceptedRequest)
            try values.encodeIfPresent(settledRequestRecord, forKey: .settledRequestRecord)
        }

        static func matchesSource(_ record: DownloadRecord, _ request: DownloadAcceptancePayload) -> Bool {
            record.guid == request.context.guid && record.podcastUrl == (request.context.podcastURL ?? "")
                && record.audioUrl == request.context.originalAudioURL
        }
    }
    private let lock = NSLock()
    private let root: URL
    private let hook: Hook?
    private let files = FileManager.default

    init(directory: URL, hook: Hook? = nil) {
        root = directory.appendingPathComponent(".download-resume", isDirectory: true)
        self.hook = hook
    }

    static func key(_ guid: String) -> String {
        SHA256.hash(data: Data(guid.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func ownerURL(_ guid: String) -> URL { root.appendingPathComponent("owner-\(Self.key(guid)).json") }
    private func generationURL(_ guid: String) -> URL { root.appendingPathComponent("generation-\(Self.key(guid)).json") }
    private func unitURL(_ id: UUID, prepared: Bool = false) -> URL {
        root.appendingPathComponent("\(prepared ? "prepared" : "ready")-\(id.uuidString.lowercased())", isDirectory: true)
    }
    private func readOwner(_ guid: String) throws -> Owner? {
        let url = ownerURL(guid)
        guard files.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Owner.self, from: Data(contentsOf: url))
    }
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    /// A newer accepted intent permanently supersedes older completed units, including after restart.
    func accept(guid: String, id: UUID) throws -> UInt64 {
        try lock.withLock {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let old = try readOwner(guid)
            if old?.transferID == id, let old { return old.generation }
            let highWaterURL = generationURL(guid)
            let highWater = files.fileExists(atPath: highWaterURL.path)
                ? try JSONDecoder().decode(UInt64.self, from: Data(contentsOf: highWaterURL)) : 0
            let previous = max(old?.generation ?? 0, highWater)
            guard previous < UInt64.max else { throw DownloadSourceMetadataStore.MutationError.invalidContext }
            let owner = Owner(generation: previous + 1, transferID: id)
            // Persist order before granting authority. This survives even the fail-closed unlink fallback,
            // and keeps delegate acceptance to fixed-size reads/writes, with no recovery-directory scan.
            try write(owner.generation, to: highWaterURL)
            try write(owner, to: ownerURL(guid))
            return owner.generation
        }
    }

    /// A bounded snapshot used only around the source actor's async acceptance boundary.
    func acceptanceOwnerSnapshot(guid: String) throws -> Data? {
        try lock.withLock { try ownerDataOwnedByLock(guid) }
    }

    private func ownerDataOwnedByLock(_ guid: String) throws -> Data? {
        let url = ownerURL(guid)
        return files.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }

    func acceptRequest(_ payload: DownloadAcceptancePayload, expectedOwner: Data?) throws -> DownloadRequestReceipt {
        try lock.withLock {
            try Task.checkCancellation()
            try payload.validate()
            let guid = payload.context.guid
            guard let id = payload.context.transferID else { throw DownloadAcceptanceError.invalidRequest }
            let bytes = try ownerDataOwnedByLock(guid)
            let old = try readOwner(guid)
            guard old?.invalidAcceptedRequest != true else { throw DownloadAcceptanceError.unavailable }
            guard old?.acceptedRequest.map({ $0.context.guid == guid }) ?? true else {
                throw DownloadAcceptanceError.conflictingRequest
            }
            if let old, old.transferID == id, let accepted = old.acceptedRequest {
                guard old.settledRequestRecord == nil else { throw DownloadAcceptanceError.unavailable }
                guard accepted == payload else { throw DownloadAcceptanceError.conflictingRequest }
                return DownloadRequestReceipt(generation: old.generation, payload: accepted)
            }
            guard bytes == expectedOwner else { throw CancellationError() }
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            let generation: UInt64
            if let old, old.transferID == id {
                guard old.generation > 0 else { throw DownloadAcceptanceError.invalidRequest }
                generation = old.generation
            } else {
                let highWaterURL = generationURL(guid)
                let highWater = files.fileExists(atPath: highWaterURL.path)
                    ? try JSONDecoder().decode(UInt64.self, from: Data(contentsOf: highWaterURL)) : 0
                let previous = max(old?.generation ?? 0, highWater)
                guard previous < UInt64.max else { throw DownloadAcceptanceError.invalidRequest }
                generation = previous + 1
                // Preserve the monotonic order, even when the following owner write fails.
                try write(generation, to: highWaterURL)
            }
            try write(Owner(generation: generation, transferID: id, acceptedRequest: payload), to: ownerURL(guid))
            return DownloadRequestReceipt(generation: generation, payload: payload)
        }
    }

    func acceptedRequest(guid: String) throws -> DownloadRequestReceipt? {
        try lock.withLock {
            guard let state = try requestStateOwnedByLock(guid), state.settledRecord == nil else { return nil }
            return state.receipt
        }
    }

    private func requestStateOwnedByLock(_ guid: String) throws -> DownloadRequestRecoveryState? {
        guard let owner = try readOwner(guid) else { return nil }
        guard !owner.invalidAcceptedRequest else { throw DownloadAcceptanceError.unavailable }
        guard let request = owner.acceptedRequest, let id = owner.transferID else { return nil }
        guard request.context.guid == guid, request.context.transferID == id, owner.generation > 0 else {
            throw DownloadAcceptanceError.invalidRequest
        }
        return DownloadRequestRecoveryState(receipt: DownloadRequestReceipt(generation: owner.generation,
            payload: request), settledRecord: owner.settledRequestRecord)
    }

    func requestRecoveryState(guid: String) throws -> DownloadRequestRecoveryState? {
        try lock.withLock { try requestStateOwnedByLock(guid) }
    }

    func requestRecoveryStates() throws -> [DownloadRequestRecoveryState] {
        try lock.withLock {
            guard files.fileExists(atPath: root.path) else { return [] }
            var result: [DownloadRequestRecoveryState] = []
            // Matched by name, as in `unitsOwnedByLock`: the listing is symlink-resolved and `ownerURL` is not.
            for url in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
                try Task.checkCancellation()
                guard url.lastPathComponent.hasPrefix("owner-"), url.pathExtension == "json",
                      (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                      let owner = try? JSONDecoder().decode(Owner.self, from: Data(contentsOf: url)),
                      let payload = owner.acceptedRequest, !owner.invalidAcceptedRequest,
                      url.lastPathComponent == ownerURL(payload.context.guid).lastPathComponent,
                      let state = try? requestStateOwnedByLock(payload.context.guid) else { continue }
                result.append(state)
            }
            return result.sorted { $0.receipt.payload.context.guid < $1.receipt.payload.context.guid }
        }
    }

    /// Explicit Download Now permits cellular for exactly this accepted request. Keep the original
    /// UUID/generation and discovery origin; an unrelated replacement or terminal decision wins.
    func permitCellularForAcceptedRequest(_ receipt: DownloadRequestReceipt) throws -> DownloadRequestReceipt {
        try lock.withLock {
            try Task.checkCancellation()
            let guid = receipt.payload.context.guid
            let permitted = DownloadRequestReceipt(generation: receipt.generation,
                payload: receipt.payload.permittingCellular())
            try permitted.payload.validate()
            guard let state = try requestStateOwnedByLock(guid), state.settledRecord == nil,
                  state.receipt == receipt || state.receipt == permitted else {
                throw DownloadAcceptanceError.unavailable
            }
            if state.receipt == permitted { return permitted }
            try Task.checkCancellation()
            try write(Owner(generation: permitted.generation, transferID: permitted.payload.context.transferID,
                acceptedRequest: permitted.payload), to: ownerURL(guid))
            return permitted
        }
    }

    /// The captured terminal record and nonreplayable decision share the owner atomic write.
    /// UUID/generation remain available to the request owner until explicit cancellation or a newer request.
    func settleAcceptedRequest(_ receipt: DownloadRequestReceipt, record: DownloadRecord) throws -> DownloadRecord? {
        try lock.withLock {
            let guid = receipt.payload.context.guid
            try hook?(.acceptedSettlementRead)
            let permitted = DownloadRequestReceipt(generation: receipt.generation,
                payload: receipt.payload.permittingCellular())
            guard let state = try requestStateOwnedByLock(guid),
                  state.receipt == receipt || state.receipt == permitted else { return nil }
            guard Owner.matchesSource(record, receipt.payload) else { throw DownloadAcceptanceError.invalidRequest }
            // Download Now may have committed its exact monotonic permission successor while the
            // terminal caller was suspended. Keep that authority and return what actually lands.
            var terminal = record
            terminal.cellularAllowed = state.receipt.payload.download.cellularAllowed
            if let settled = state.settledRecord { return settled == terminal ? settled : nil }
            try hook?(.acceptedSettlementWrite)
            try write(Owner(generation: state.receipt.generation, transferID: state.receipt.payload.context.transferID,
                acceptedRequest: state.receipt.payload, settledRequestRecord: terminal), to: ownerURL(guid))
            return terminal
        }
    }

    func generation(guid: String, id: UUID) throws -> UInt64 {
        try lock.withLock {
            guard let owner = try readOwner(guid), owner.transferID == id else { throw CancellationError() }
            return owner.generation
        }
    }

    func hasOwnershipHistory(guid: String) -> Bool {
        lock.withLock {
            files.fileExists(atPath: ownerURL(guid).path) || files.fileExists(atPath: generationURL(guid).path)
        }
    }

    /// Historical display metadata is not permission to recreate a retired transfer. The high-water
    /// file distinguishes a fail-closed owner unlink from a legacy download that never had an owner.
    func isRetired(guid: String) -> Bool {
        lock.withLock {
            if files.fileExists(atPath: ownerURL(guid).path) {
                guard let owner = try? readOwner(guid) else { return true }
                return owner.transferID == nil
            }
            return files.fileExists(atPath: generationURL(guid).path)
        }
    }

    func acceptsRestoredTransfer(_ context: DownloadTaskSourceContext) throws -> Bool {
        if let id = context.transferID { return (try? generation(guid: context.guid, id: id)) != nil }
        // A legacy task has no UUID. It can only predate this installation's first owned intent.
        return !hasOwnershipHistory(guid: context.guid)
    }

    /// Live transport registration is narrower than completed-byte authority. A settled request keeps
    /// its UUID/generation for valid retained bytes, but an OS task snapshot cannot make it live again.
    func acceptsRestoredLiveTransfer(_ context: DownloadTaskSourceContext) throws -> Bool {
        try lock.withLock {
            guard let id = context.transferID else {
                return !files.fileExists(atPath: ownerURL(context.guid).path)
                    && !files.fileExists(atPath: generationURL(context.guid).path)
            }
            guard let owner = try readOwner(context.guid), owner.transferID == id,
                  !owner.invalidAcceptedRequest, owner.settledRequestRecord == nil else { return false }
            if let request = owner.acceptedRequest { return request.context == context }
            return true // Token-only legacy ownership still registers its existing transport.
        }
    }

    func isCurrent(_ record: CompletedDownloadRecoveryRecord) throws -> Bool {
        try lock.withLock { try currentOwnedByLock(record) }
    }
    private func currentOwnedByLock(_ record: CompletedDownloadRecoveryRecord) throws -> Bool {
        let owner = try readOwner(record.context.guid)
        return owner?.transferID == record.transferID && owner?.generation == record.generation
    }

    /// A failed tombstone falls back to unlinking authority. Unowned bytes can never replay.
    func invalidate(guid: String) throws {
        try lock.withLock {
            let url = ownerURL(guid)
            let hadOwner = files.fileExists(atPath: url.path)
            do {
                try files.createDirectory(at: root, withIntermediateDirectories: true)
                try hook?(.retiring)
                let generation = try readOwner(guid)?.generation ?? 0
                try write(Owner(generation: generation, transferID: nil), to: url)
            } catch {
                guard hadOwner else { throw error }
                try files.removeItem(at: url)
            }
        }
    }

    func retainCompletedDownload(temporaryURL: URL, record: CompletedDownloadRecoveryRecord) throws -> URL {
        try lock.withLock {
            try validate(record)
            guard try currentOwnedByLock(record) else { throw CancellationError() }
            let prepared = unitURL(record.transferID, prepared: true)
            try files.createDirectory(at: prepared, withIntermediateDirectories: true)
            try write(record, to: prepared.appendingPathComponent("record.json"))
            try hook?(.recordWritten)
            let payload = prepared.appendingPathComponent(record.payloadName)
            try files.moveItem(at: temporaryURL, to: payload)
            try hook?(.payloadMoved)
            let ready = unitURL(record.transferID)
            try files.moveItem(at: prepared, to: ready)
            try hook?(.published)
            return ready.appendingPathComponent(record.payloadName)
        }
    }

    /// Complete prepared units are just as recoverable as published ones. Invalid evidence is left intact.
    func recoverableCompletedDownloads() throws -> [CompletedDownloadRecoveryRecord] {
        try lock.withLock {
            // A damaged owner invalidates only its own unit. Keep those bytes as evidence while allowing
            // unrelated valid units and already playable downloads to initialize normally.
            try unitsOwnedByLock().filter { (try? currentOwnedByLock($0)) == true }
        }
    }
    func allUnits() throws -> [CompletedDownloadRecoveryRecord] { try lock.withLock { try unitsOwnedByLock() } }
    private func unitsOwnedByLock() throws -> [CompletedDownloadRecoveryRecord] {
        guard files.fileExists(atPath: root.path) else { return [] }
        var result: [CompletedDownloadRecoveryRecord] = []
        // A listing comes back symlink-resolved (a device's /var is /private/var) while `unitURL` is built from the
        // unresolved root, so an entry is matched by name. Every entry is a direct child of `root`.
        for url in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            guard url.lastPathComponent.hasPrefix("prepared-") || url.lastPathComponent.hasPrefix("ready-"),
                  (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                  let data = try? Data(contentsOf: url.appendingPathComponent("record.json")),
                  let record = try? JSONDecoder().decode(CompletedDownloadRecoveryRecord.self, from: data),
                  (try? validate(record)) != nil,
                  url.lastPathComponent == unitURL(record.transferID).lastPathComponent
                    || url.lastPathComponent == unitURL(record.transferID, prepared: true).lastPathComponent,
                  let attrs = try? files.attributesOfItem(atPath: url.appendingPathComponent(record.payloadName).path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? NSNumber)?.int64Value ?? 0 > 0 else { continue }
            // A process may have ended after moving the sole bytes but before publishing readiness.
            let ready = unitURL(record.transferID)
            if url.lastPathComponent != ready.lastPathComponent && !files.fileExists(atPath: ready.path) {
                try files.moveItem(at: url, to: ready)
            }
            result.append(record)
        }
        return result.sorted { $0.generation < $1.generation }
    }
    private func validate(_ record: CompletedDownloadRecoveryRecord) throws {
        guard record.version == 1, record.generation > 0, !record.context.guid.isEmpty,
              record.download.guid == record.context.guid, record.payloadName == "payload",
              record.requestURL.scheme == "https" || record.requestURL.scheme == "http",
              !record.destinationName.contains("/"),
              record.responseStatus.map({ (200..<300).contains($0) }) ?? true else {
            throw DownloadSourceMetadataStore.MutationError.invalidContext
        }
    }
    func payloadURL(_ record: CompletedDownloadRecoveryRecord) -> URL {
        unitURL(record.transferID).appendingPathComponent(record.payloadName)
    }
    private func existingUnitOwnedByLock(_ id: UUID) -> URL {
        let ready = unitURL(id)
        return files.fileExists(atPath: ready.path) ? ready : unitURL(id, prepared: true)
    }
    func update(_ record: CompletedDownloadRecoveryRecord, requireCurrent: Bool = true) throws {
        try lock.withLock {
            if requireCurrent, try !currentOwnedByLock(record) { throw CancellationError() }
            try write(record, to: existingUnitOwnedByLock(record.transferID).appendingPathComponent("record.json"))
        }
    }
    /// Unknown or damaged ownership is evidence, not permission to delete retained bytes.
    private func isProvenObsoleteOwnedByLock(_ record: CompletedDownloadRecoveryRecord) -> Bool {
        let url = ownerURL(record.context.guid)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let owner = try? readOwner(record.context.guid), !owner.invalidAcceptedRequest else { return false }
        if owner.transferID == nil { return owner.generation >= record.generation }
        return owner.transferID != record.transferID && owner.generation > record.generation
    }

    func isProvenObsolete(_ record: CompletedDownloadRecoveryRecord) -> Bool {
        lock.withLock { isProvenObsoleteOwnedByLock(record) }
    }

    /// Recheck under the same lock as removal: a replacement may have acquired ownership meanwhile.
    func discardIfProvenObsolete(_ record: CompletedDownloadRecoveryRecord) throws {
        try lock.withLock {
            guard isProvenObsoleteOwnedByLock(record) else { return }
            for url in [unitURL(record.transferID), unitURL(record.transferID, prepared: true)]
                where files.fileExists(atPath: url.path) {
                try files.removeItem(at: url)
            }
        }
    }

    /// Removes only this unit, never a newer transfer's owner or payload.
    func retireCompletedDownload(id: UUID) throws {
        try lock.withLock {
            for url in [unitURL(id), unitURL(id, prepared: true)] where files.fileExists(atPath: url.path) {
                try files.removeItem(at: url)
            }
        }
    }
}
