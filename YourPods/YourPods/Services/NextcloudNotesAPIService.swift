import Foundation
import os

/// REST client for the Nextcloud Notes API v1.
///
/// Uses `POST/PUT /index.php/apps/notes/api/v1/notes` to create/update notes
/// as first-class Nextcloud Notes objects. Requires the Nextcloud Notes app
/// to be installed on the server.
///
/// Available to ALL users with a Nextcloud/gPodder profile — not gated behind Pro.
struct NextcloudNotesAPIService {
    private static let logger = Logger(subsystem: "com.yourpods", category: "nextcloud.notes.api")

    /// Base API path for Nextcloud Notes v1.
    static let apiPath = "/index.php/apps/notes/api/v1/notes"

    // MARK: - Note JSON Construction

    /// Build a JSON dictionary for creating/updating a Nextcloud note.
    ///
    /// Returns nil if notes array is empty.
    static func buildNoteJSON(notes: [Annotation], category: String) -> [String: Any]? {
        let liveNotes = notes.filter { !$0.isSoftDeleted }
        guard let first = liveNotes.first else { return nil }

        let sorted = liveNotes.sorted { $0.timestampSec < $1.timestampSec }
        let markdown = NextcloudNotesService.generateEpisodeMarkdown(notes: sorted)

        return [
            "title": WireString.episodeIdentity(title: first.episodeTitle, url: first.episodeUrl),
            "content": markdown,
            "category": category,
            "favorite": false
        ] as [String: Any]
    }

    /// Build a category string from a podcast title.
    /// Format: `YourPods/<Podcast Title>` or just `YourPods` if nil.
    ///
    /// Part of the create-vs-update identity key — see `WireString`.
    static func category(for podcastTitle: String?) -> String {
        if let title = podcastTitle, !title.isEmpty {
            return "\(WireString.notesCategoryRoot)/\(title)"
        }
        return WireString.notesCategoryRoot
    }

    // MARK: - Sync Result

    /// Result of a Notes API sync operation.
    struct SyncResult {
        let created: Int
        let updated: Int
        let failed: Int
        let errors: [String]
        /// Episodes whose note is already current on the server.
        var skipped: Int = 0
    }

    /// Identifies *where* a note is written, so a change of server or account counts
    /// as a change to every note.
    static func destinationFingerprint(baseUrl: String, username: String) -> String {
        "\(baseUrl)\u{1}\(username)"
    }

    /// One episode's note, ready to POST or PUT.
    struct PendingNoteUpload {
        /// Ledger key — the episode URL the notes were grouped by.
        let ledgerId: String
        let title: String
        let category: String
        let json: [String: Any]
        /// Everything the server would store, flattened. What the ledger digests.
        let fingerprint: String
    }

    /// The episodes whose note differs from what this device last uploaded.
    ///
    /// Split out of `syncToNextcloud` so the decision is testable without a network.
    /// A `nil` ledger reproduces the old behaviour: every episode, every cycle.
    /// - Parameter destination: server and account. Folded into the fingerprint so a
    ///   user who repoints the app at a different Nextcloud does not find every note
    ///   already "current" on a server that has never seen one of them.
    static func uploadsNeeded(annotations: [Annotation],
                              ledger: NotesUploadLedger?,
                              destination: String) -> [PendingNoteUpload] {
        let liveAnnotations = annotations.filter { !$0.isSoftDeleted }
        let grouped = Dictionary(grouping: liveAnnotations) { $0.episodeUrl }

        var pending: [PendingNoteUpload] = []
        for (episodeUrl, notes) in grouped {
            let sorted = notes.sorted { $0.timestampSec < $1.timestampSec }
            guard let first = sorted.first else { continue }

            let cat = category(for: first.podcastTitle)
            guard let json = buildNoteJSON(notes: sorted, category: cat) else { continue }
            let title = WireString.episodeIdentity(title: first.episodeTitle, url: first.episodeUrl)
            let content = (json["content"] as? String) ?? ""
            // Title and category are the create-vs-update identity key, so a change to
            // either has to count as a change even when the body is untouched.
            let fingerprint = "\(destination)\u{1}\(title)\u{1}\(cat)\u{1}\(content)"

            if let ledger, !ledger.needsUpload(id: episodeUrl, content: fingerprint) { continue }
            pending.append(PendingNoteUpload(ledgerId: episodeUrl, title: title,
                                             category: cat, json: json, fingerprint: fingerprint))
        }
        return pending
    }

    // MARK: - API Operations

    /// Sync all non-deleted annotations to Nextcloud via the Notes REST API.
    ///
    /// Groups annotations by episode, creates/updates one note per episode.
    /// Uses GET to check for existing notes, then POST (create) or PUT (update).
    /// - Parameter ledgerProfileId: the active profile, used to look up what this
    ///   device already uploaded. `nil` disables the ledger and re-uploads everything,
    ///   which is what every sync cycle used to do.
    @MainActor
    static func syncToNextcloud(
        annotations: [Annotation],
        baseUrl: String,
        username: String,
        password: String,
        ledgerProfileId: String? = nil
    ) async -> SyncResult {
        var ledger = ledgerProfileId.map { NotesUploadLedger(profileId: $0) }
        let liveAnnotations = annotations.filter { !$0.isSoftDeleted }
        guard !liveAnnotations.isEmpty else {
            // Prune *before* returning — see the twin of this in `NextcloudNotesService`.
            // Returning first stranded the whole digest map when the user deleted every
            // note, so a re-created identical note was never uploaded again.
            ledger?.prune(keeping: [])
            return SyncResult(created: 0, updated: 0, failed: 0, errors: [])
        }

        let destination = destinationFingerprint(baseUrl: baseUrl, username: username)
        let liveEpisodeUrls = Set(liveAnnotations.map(\.episodeUrl))
        let pending = uploadsNeeded(annotations: liveAnnotations, ledger: ledger, destination: destination)
        let skipped = liveEpisodeUrls.count - pending.count

        // Nothing changed — skip the listing round-trip too, not just the writes.
        guard !pending.isEmpty else {
            ledger?.prune(keeping: liveEpisodeUrls)
            logger.info("Notes API sync: nothing to upload — \(skipped) note(s) already current")
            return SyncResult(created: 0, updated: 0, failed: 0, errors: [], skipped: skipped)
        }

        let base = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl

        // Fetch existing notes to detect updates vs creates
        let existingNotes: [[String: Any]]
        do {
            existingNotes = try await listNotes(base: base, username: username, password: password)
        } catch {
            logger.error("Failed to list existing notes: \(error.localizedDescription)")
            return SyncResult(created: 0, updated: 0, failed: pending.count,
                              errors: ["Failed to list notes: \(error.localizedDescription)"])
        }

        var created = 0
        var updated = 0
        var failed = 0
        var errors: [String] = []

        for upload in pending {
            // Check if note already exists (match by title + category)
            let existingId = existingNotes.first(where: {
                ($0["title"] as? String) == upload.title && ($0["category"] as? String) == upload.category
            }).flatMap { $0["id"] as? Int }

            do {
                // Serialised here, on the main actor, so the non-Sendable `[String: Any]`
                // never crosses into the nonisolated helpers — only these bytes do. Same
                // `JSONSerialization.data(withJSONObject:)` call the helpers made themselves,
                // so the request body is byte-for-byte what it was.
                let body = try JSONSerialization.data(withJSONObject: upload.json)
                if let noteId = existingId {
                    try await updateNote(base: base, noteId: noteId, body: body,
                                         username: username, password: password)
                    updated += 1
                } else {
                    try await createNote(base: base, body: body,
                                         username: username, password: password)
                    created += 1
                }
                // Recorded only once the server has it — a failure retries next cycle.
                ledger?.record(id: upload.ledgerId, content: upload.fingerprint)
            } catch {
                failed += 1
                errors.append("\(upload.title): \(error.localizedDescription)")
                logger.warning("Failed to sync note '\(upload.title)': \(error.localizedDescription)")
            }
        }

        ledger?.prune(keeping: liveEpisodeUrls)

        logger.info("Notes API sync complete: \(created) created, \(updated) updated, \(failed) failed, \(skipped) unchanged")
        return SyncResult(created: created, updated: updated, failed: failed, errors: errors, skipped: skipped)
    }

    // MARK: - HTTP Operations

    /// List all notes via GET /api/v1/notes.
    static func listNotes(base: String, username: String, password: String) async throws -> [[String: Any]] {
        guard let request = listNotesRequest(base: base, username: username, password: password) else {
            throw NotesAPIError.invalidURL
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard status == 200 else {
            throw NotesAPIError.listFailed(status: status)
        }

        guard let notes = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return notes
    }

    /// The GET that lists the user's notes; nil for an address that is not a URL.
    static func listNotesRequest(base: String, username: String, password: String) -> URLRequest? {
        // Only id, title and category choose create vs update: leave every note's body out of the list.
        guard var components = URLComponents(string: base + apiPath) else { return nil }
        components.queryItems = [URLQueryItem(name: "exclude", value: "content")]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.applyYourPodsUserAgent()
        addAuth(to: &request, username: username, password: password)
        return request
    }

    /// Create a new note via POST /api/v1/notes.
    static func createNote(base: String, body: Data, username: String, password: String) async throws {
        guard let url = URL(string: base + apiPath) else {
            throw NotesAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.httpBody = body
        request.applyYourPodsUserAgent()
        addAuth(to: &request, username: username, password: password)

        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard status == 200 || status == 201 else {
            throw NotesAPIError.createFailed(status: status)
        }
    }

    /// Update an existing note via PUT /api/v1/notes/{id}.
    static func updateNote(base: String, noteId: Int, body: Data, username: String, password: String) async throws {
        guard let url = URL(string: base + apiPath + "/\(noteId)") else {
            throw NotesAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.httpBody = body
        request.applyYourPodsUserAgent()
        addAuth(to: &request, username: username, password: password)

        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard status == 200 else {
            throw NotesAPIError.updateFailed(status: status)
        }
    }

    /// Check if the Notes API is available on this Nextcloud instance.
    /// Returns true if GET /api/v1/notes returns 200.
    static func isAvailable(base: String, username: String, password: String) async -> Bool {
        do {
            _ = try await listNotes(base: base, username: username, password: password)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Helpers

    private static func addAuth(to request: inout URLRequest, username: String, password: String) {
        let credentials = "\(username):\(password)"
        let encoded = Data(credentials.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
    }

    /// Errors specific to Nextcloud Notes API operations.
    enum NotesAPIError: LocalizedError {
        case invalidURL
        case listFailed(status: Int)
        case createFailed(status: Int)
        case updateFailed(status: Int)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid Nextcloud Notes API URL"
            case .listFailed(let status): return "Failed to list notes (HTTP \(status))"
            case .createFailed(let status): return "Failed to create note (HTTP \(status))"
            case .updateFailed(let status): return "Failed to update note (HTTP \(status))"
            }
        }
    }
}
