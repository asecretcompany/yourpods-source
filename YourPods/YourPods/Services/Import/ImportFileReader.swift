// YourPods/YourPods/Services/Import/ImportFileReader.swift
import Foundation
import os

/// Why a file gave nothing to review.
enum ImportFileProblem: Sendable, Equatable {
    case noPodcasts
    case notOPML
    case tooLarge
    case unreadable
}

/// What reading one file gave.
enum ImportFileOutcome: Sendable, Equatable {
    case candidates([ImportCandidate], recoveredCount: Int?)
    case problem(ImportFileProblem)
}

/// Reads an OPML file the user picked, dropped, pasted or opened in the app.
enum ImportFileReader {
    private static let logger = Logger(subsystem: "com.yourpods", category: "import")

    /// Files over 10 MB are refused before parsing.
    static let maxBytes = 10 * 1024 * 1024

    /// Content, not extension: the first text is `<?xml` or `<opml`, in any letter case.
    static func looksLikeOPML(_ data: Data) -> Bool {
        let head = OPMLReader.decodedText(data.prefix(1_024))
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .lowercased()
        return head.hasPrefix("<?xml") || head.hasPrefix("<opml")
    }

    /// A file that looks like OPML but yields no shows is `.noPodcasts`: `recoveredCount` is only reported
    /// alongside at least one candidate, so "recovered 0" never reaches the user.
    static func read(_ data: Data, fileName: String) -> ImportFileOutcome {
        guard data.count <= maxBytes else { return .problem(.tooLarge) }
        guard looksLikeOPML(data) else { return .problem(.notOPML) }
        let result = OPMLReader.read(data)
        let candidates = ImportCandidate.candidates(from: result, origin: .file(name: fileName))
        guard !candidates.isEmpty else { return .problem(.noPodcasts) }
        return .candidates(candidates, recoveredCount: result.recoveredCount)
    }

    /// Reads a file URL: security-scoped for the read only, size checked before reading. "Open in YourPods"
    /// copies the file into the app's own inbox (`isInboxCopy`); that copy is removed when this returns, whatever the outcome.
    /// Call it off the main actor.
    static func read(fileAt url: URL,
                     documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                     temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                     bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> ImportFileOutcome {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // The inbox copy was made for this one read, so it goes whatever comes of it (too large, unreadable, read).
        defer {
            if isInboxCopy(url, documents: documents, temporaryDirectory: temporaryDirectory, bundleIdentifier: bundleIdentifier) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxBytes {
            return .problem(.tooLarge)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            logger.error("Import: the file couldn't be read: \(error.localizedDescription, privacy: .private)")
            return .problem(.unreadable)
        }
        return read(data, fileName: url.lastPathComponent)
    }

    /// Whether this is the system's copy in this app's own inbox (iOS "Open in" / "Copy to YourPods", with
    /// `LSSupportsOpeningDocumentsInPlace` false): `Documents/Inbox`, or `<tmp>/<bundle id>-Inbox`, which is
    /// where iOS 27 delivers it. It compares whole standardized, symlink-resolved directory paths against the app's own
    /// container, never a path suffix: a Mac user's real `~/Documents/Inbox` must never match, because the copy is
    /// deleted after reading. The Mac opens files in place, so it never has an inbox copy.
    static func isInboxCopy(_ url: URL,
                            documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                            temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                            bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        #if os(iOS)
        func resolved(_ directory: URL) -> String {
            directory.standardizedFileURL.resolvingSymlinksInPath().path
        }
        let parent = resolved(url.deletingLastPathComponent())
        if let documents, parent == resolved(documents.appendingPathComponent("Inbox", isDirectory: true)) {
            return true
        }
        if let bundleIdentifier, !bundleIdentifier.isEmpty,
           parent == resolved(temporaryDirectory.appendingPathComponent("\(bundleIdentifier)-Inbox", isDirectory: true)) {
            return true
        }
        return false
        #else
        return false
        #endif
    }
}

extension ImportCandidate {
    /// One candidate per show, in `orderedImportPlan()` order. An address the app can't add
    /// (not http(s), no host, over 2,048 bytes) becomes a `.notFound` row, so it reaches Can't Add with its name.
    static func candidates(from result: OPMLImportResult, origin: ImportOrigin) -> [ImportCandidate] {
        let plan = result.orderedImportPlan()
        return plan.urls.map { url in
            ImportCandidate(
                feedURL: url,
                title: result.titles[url],
                folder: plan.groupForUrl[url],
                settings: result.podcastSettings[url],
                credentials: result.credentials[url],
                origin: origin,
                problem: FeedAddress.isAddable(url) ? nil : .notFound
            )
        }
    }
}
