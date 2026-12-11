// YourPods/YourPods/Views/EpisodeExport/EpisodeExportSession.swift
import Foundation
import os

/// What the export sheet must give back when it closes: the pending loads and the temporary files it
/// handed out. Closing while Ultra or the transcript is still loading cancels those loads, writes no
/// file and leaves no temporary file behind (plan Review Focus 5).
///
/// One instance per sheet. `close(cancelLoads:)` is idempotent, because a sheet can report its disappearance
/// more than once, and a file that finishes building after the close is removed at once.
@MainActor
final class EpisodeExportSession {
    private static let log = Logger(subsystem: "com.yourpods", category: "export")

    private(set) var isClosed = false
    /// How many files were handed over for removal (tracked ones at close, and late ones at once).
    private(set) var removedFileCount = 0
    private var temporaryFiles: [URL] = []
    private var removals: [Task<Void, Never>] = []

    /// Remembers a temporary file this sheet created, to remove when the sheet closes.
    ///
    /// - Returns: `false` when the sheet had already closed. The file is then removed on the spot and must
    ///   not be shown to anyone.
    @discardableResult
    func track(_ url: URL) -> Bool {
        guard !isClosed else {
            removeOffMain([url])
            Self.log.debug("⟦EXPORT⟧ session: a file finished after the sheet closed; removed")
            return false
        }
        temporaryFiles.append(url)
        return true
    }

    /// Closes the session once: runs `cancelLoads`, then removes every tracked temporary file. A second
    /// call does nothing.
    func close(cancelLoads: () -> Void) {
        guard !isClosed else {
            Self.log.debug("⟦EXPORT⟧ session: close ignored, already closed")
            return
        }
        isClosed = true
        cancelLoads()
        let files = temporaryFiles
        temporaryFiles.removeAll()
        removeOffMain(files)
        Self.log.debug("⟦EXPORT⟧ session closed; removing \(files.count) temporary file(s)")
    }

    /// The backstop for a sheet whose view identity goes away without `onDisappear` closing it (a close deferred by a hand-off is
    /// never retried): whatever is still tracked is removed. After `close(cancelLoads:)` the list is empty, so nothing is removed twice.
    /// Only the `Sendable` stored `[URL]` is read here, because a deinit is not main-actor isolated.
    deinit {
        let files = temporaryFiles
        guard !files.isEmpty else { return }
        // A fresh logger: the static one is main-actor isolated.
        Logger(subsystem: "com.yourpods", category: "export")
            .debug("⟦EXPORT⟧ session released unclosed; removing \(files.count) temporary file(s)")
        Task.detached(priority: .utility) {
            for url in files { EpisodeExportDelivery.removeTemporaryFile(url) }
        }
    }

    /// Waits until the removals started so far have finished. For tests.
    func settled() async {
        for removal in removals { await removal.value }
    }

    /// File removal does `resolvingSymlinksInPath` and `removeItem`: kept off the main actor like the writes.
    private func removeOffMain(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        removedFileCount += urls.count
        removals.append(Task.detached(priority: .utility) {
            for url in urls { EpisodeExportDelivery.removeTemporaryFile(url) }
        })
    }
}
