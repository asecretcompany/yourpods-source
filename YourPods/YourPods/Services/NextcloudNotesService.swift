import Foundation
import os

/// Syncs notes to a user's Nextcloud instance via WebDAV PUT.
///
/// Each episode gets one `.md` file under `/remote.php/dav/files/<username>/Notes/YourPods/`.
/// No YAML frontmatter — matches the web's Nextcloud export format.
/// Uses the same credentials already stored for gPodder sync.
struct NextcloudNotesService {
    private static let logger = Logger(subsystem: "com.yourpods", category: "nextcloud.notes")

    /// Default remote folder path (relative to user's WebDAV root).
    static let defaultFolder = "Notes/YourPods"

    // MARK: - Public API

    /// Result of a sync operation.
    struct SyncResult {
        let uploaded: Int
        let failed: Int
        let errors: [String]
        /// Episodes whose note file is already byte-identical on the server.
        var skipped: Int = 0
    }

    /// One episode's note file, ready to PUT.
    struct PendingUpload {
        /// Ledger key — the episode URL, which is also what the grouping is keyed by.
        let ledgerId: String
        let filename: String
        let markdown: String
        /// What the ledger records: the markdown plus the destination it was written to.
        let digested: String
    }

    /// Identifies *where* a note file is written, so a change of server, account or
    /// folder counts as a change to every note.
    static func destinationFingerprint(baseUrl: String, username: String, folder: String) -> String {
        "\(baseUrl)\u{1}\(username)\u{1}\(folder)"
    }

    /// The episodes whose note file differs from what this device last uploaded.
    ///
    /// Split out from `syncToNextcloud` so the decision — the whole of the fix — is
    /// testable without a network. Passing a `nil` ledger reproduces the old
    /// behaviour: everything is pending, every cycle.
    /// - Parameter destination: where these files are being written — server, account
    ///   and folder. Folded into the digest rather than compared separately, because the
    ///   only question the ledger answers is "is the remote copy already this?", and the
    ///   remote copy is identified by *where* it is as much as by what is in it. Without
    ///   it, changing the notes folder in Settings leaves every digest matching, so
    ///   nothing is ever written to the new folder and the notes appear to vanish.
    static func uploadsNeeded(annotations: [Annotation],
                              ledger: NotesUploadLedger?,
                              destination: String) -> [PendingUpload] {
        let liveAnnotations = annotations.filter { !$0.isSoftDeleted }
        let grouped = Dictionary(grouping: liveAnnotations) { $0.episodeUrl }

        var pending: [PendingUpload] = []
        for (episodeUrl, notes) in grouped {
            let sorted = notes.sorted { $0.timestampSec < $1.timestampSec }
            guard let first = sorted.first else { continue }

            let markdown = generateEpisodeMarkdown(notes: sorted)
            let filename = sanitizeFilename(first.episodeTitle ?? first.episodeUrl) + ".md"

            // The episode title is the markdown's own H1, so a renamed file always
            // carries changed content — one digest covers both.
            let digested = "\(destination)\u{1}\(markdown)"
            if let ledger, !ledger.needsUpload(id: episodeUrl, content: digested) { continue }
            pending.append(PendingUpload(ledgerId: episodeUrl, filename: filename,
                                         markdown: markdown, digested: digested))
        }
        return pending
    }

    /// Sync all non-deleted annotations to Nextcloud as `.md` files via WebDAV PUT.
    ///
    /// - Parameters:
    ///   - annotations: All annotations to export.
    ///   - baseUrl: Nextcloud server URL (e.g. `https://cloud.example.com`).
    ///   - username: Nextcloud username.
    ///   - password: App password from Keychain.
    ///   - folder: Remote folder path (default: `Notes/YourPods`).
    /// - Returns: A `SyncResult` with counts and any errors.
    /// - Parameter ledgerProfileId: the active profile, used to look up what this
    ///   device already uploaded. `nil` disables the ledger and re-uploads everything,
    ///   which is what every sync cycle used to do.
    @MainActor
    static func syncToNextcloud(
        annotations: [Annotation],
        baseUrl: String,
        username: String,
        password: String,
        folder: String = defaultFolder,
        ledgerProfileId: String? = nil
    ) async -> SyncResult {
        var ledger = ledgerProfileId.map { NotesUploadLedger(profileId: $0) }
        let liveAnnotations = annotations.filter { !$0.isSoftDeleted }
        guard !liveAnnotations.isEmpty else {
            // Prune *before* returning. This return used to come first, so deleting every
            // note stranded the whole digest map: re-creating a note with the same episode
            // URL and the same text then matched a stale digest and was never uploaded.
            ledger?.prune(keeping: [])
            return SyncResult(uploaded: 0, failed: 0, errors: [])
        }

        let destination = destinationFingerprint(baseUrl: baseUrl, username: username, folder: folder)
        let liveEpisodeUrls = Set(liveAnnotations.map(\.episodeUrl))
        let pending = uploadsNeeded(annotations: liveAnnotations, ledger: ledger, destination: destination)
        let skipped = liveEpisodeUrls.count - pending.count

        // Nothing changed — don't even reach for the directory. This is the steady
        // state for a user who took notes once and keeps syncing.
        guard !pending.isEmpty else {
            ledger?.prune(keeping: liveEpisodeUrls)
            logger.info("Nextcloud sync: nothing to upload — \(skipped) episode(s) already current")
            return SyncResult(uploaded: 0, failed: 0, errors: [], skipped: skipped)
        }

        // Normalize base URL
        let base = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl

        // Ensure directory exists
        let dirPath = "/remote.php/dav/files/\(username)/\(folder)/"
        do {
            try await ensureDirectory(base: base, path: dirPath, username: username, password: password)
        } catch {
            logger.error("Failed to create Nextcloud directory: \(error.localizedDescription)")
            return SyncResult(uploaded: 0, failed: pending.count, errors: ["Directory creation failed: \(error.localizedDescription)"])
        }

        var uploaded = 0
        var failed = 0
        var errors: [String] = []

        for upload in pending {
            do {
                try await putFile(base: base, path: dirPath + upload.filename, content: upload.markdown,
                                  username: username, password: password)
                uploaded += 1
                // Recorded only once the server has it. A failure records nothing and
                // therefore retries next cycle at no extra cost.
                ledger?.record(id: upload.ledgerId, content: upload.digested)
            } catch {
                failed += 1
                errors.append("\(upload.filename): \(error.localizedDescription)")
                logger.warning("Failed to upload \(upload.filename): \(error.localizedDescription)")
            }
        }

        ledger?.prune(keeping: liveEpisodeUrls)

        logger.info("Nextcloud sync complete: \(uploaded) uploaded, \(failed) failed, \(skipped) unchanged")
        return SyncResult(uploaded: uploaded, failed: failed, errors: errors, skipped: skipped)
    }

    // MARK: - Markdown Generation

    /// Generate Markdown for a single episode's notes — no YAML frontmatter.
    /// Matches the web's Nextcloud export format.
    static func generateEpisodeMarkdown(notes: [Annotation]) -> String {
        guard let first = notes.first else { return "" }

        var md = "# \(first.episodeTitle ?? "Unknown Episode")\n"
        md += "**\(first.podcastTitle ?? "Unknown Podcast")**\n\n"

        for (i, note) in notes.enumerated() {
            md += "**[\(NotesExportService.formatTime(note.timestampSec))]**"
            if let chapter = note.chapterTitle {
                md += " · \(chapter)"
            }
            md += "\n\n"

            if let transcript = note.transcriptText {
                md += "> \"\(transcript)\"\n\n"
            }

            md += "\(note.noteText)\n\n"

            if !note.tags.isEmpty {
                md += note.tags.map { "#\($0)" }.joined(separator: " ") + "\n\n"
            }

            if i < notes.count - 1 {
                md += "---\n\n"
            }
        }

        return md
    }

    // MARK: - WebDAV Operations

    /// Create directory via MKCOL if it doesn't exist.
    /// Silently succeeds if directory already exists (405 Method Not Allowed).
    static func ensureDirectory(base: String, path: String, username: String, password: String) async throws {
        // Create each path component to handle nested directories
        let components = path.split(separator: "/").filter { !$0.isEmpty }
        // Skip "remote.php/dav/files/<username>" prefix (4 components)
        let userComponents = Array(components.dropFirst(4))

        var currentPath = "/remote.php/dav/files/\(username)/"
        for component in userComponents {
            currentPath += "\(component)/"
            guard let url = URL(string: base + currentPath) else {
                throw NextcloudError.invalidURL(currentPath)
            }

            var request = URLRequest(url: url)
            request.httpMethod = "MKCOL"
            request.applyYourPodsUserAgent()
            addAuth(to: &request, username: username, password: password)

            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            // 201 Created, 405 Already Exists — both OK
            guard status == 201 || status == 405 else {
                throw NextcloudError.mkcolFailed(path: currentPath, status: status)
            }
        }
    }

    /// Upload a file via WebDAV PUT.
    static func putFile(base: String, path: String, content: String, username: String, password: String) async throws {
        guard let url = URL(string: base + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)) else {
            throw NextcloudError.invalidURL(path)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("text/markdown; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = content.data(using: .utf8)
        request.applyYourPodsUserAgent()
        addAuth(to: &request, username: username, password: password)

        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        // 201 Created, 204 No Content (overwritten) — both OK
        guard status == 201 || status == 204 else {
            throw NextcloudError.putFailed(status: status)
        }
    }

    // MARK: - Helpers

    private static func addAuth(to request: inout URLRequest, username: String, password: String) {
        let credentials = "\(username):\(password)"
        let encoded = Data(credentials.utf8).base64EncodedString()
        request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
    }

    /// Sanitize a string for use as a filename.
    /// Removes characters invalid on most filesystems, collapses whitespace.
    static func sanitizeFilename(_ name: String) -> String {
        let invalidChars = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var sanitized = name.components(separatedBy: invalidChars).joined(separator: "")
        sanitized = sanitized.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        sanitized = sanitized.trimmingCharacters(in: .whitespaces)
        // A name of only dots (`.`, `..`) would be a path segment, not a file name.
        if sanitized.allSatisfy({ $0 == "." || $0 == " " }) { sanitized = WireString.untitledEpisode }
        // Limit length to avoid filesystem issues
        if sanitized.count > 200 {
            sanitized = String(sanitized.prefix(200))
        }
        return sanitized
    }

    /// Errors specific to Nextcloud WebDAV operations.
    enum NextcloudError: LocalizedError {
        case invalidURL(String)
        case mkcolFailed(path: String, status: Int)
        case putFailed(status: Int)
        case missingCredentials

        var errorDescription: String? {
            switch self {
            case .invalidURL(let path): return "Invalid WebDAV URL: \(path)"
            case .mkcolFailed(let path, let status): return "Failed to create directory \(path) (HTTP \(status))"
            case .putFailed(let status): return "Failed to upload file (HTTP \(status))"
            case .missingCredentials: return "Nextcloud credentials not found"
            }
        }
    }
}
