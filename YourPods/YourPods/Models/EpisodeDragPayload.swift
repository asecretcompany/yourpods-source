import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A downloaded episode's audio file, under the name Finder shows when it is dragged out.
nonisolated struct EpisodeFileExport: Equatable, Sendable {
    let source: URL
    let fileName: String

    init(source: URL, fileName: String) {
        self.source = source
        self.fileName = fileName
    }

    /// The export for a download at `download`, or nil when the episode isn't downloaded. The file on disk
    /// is named after a hash of the GUID, so the name comes from the titles instead.
    init?(download: URL?, podcast: String?, episode: String?) {
        guard let download else { return nil }
        self.init(source: download, fileName: Self.fileName(
            podcast: podcast, episode: episode,
            fallback: download.deletingPathExtension().lastPathComponent,
            fileExtension: download.pathExtension))
    }

    /// "Podcast - Episode.ext", safe for Finder: no path separators or colons, no line breaks, no leading
    /// dot (which would hide the file), and within APFS's 255-byte name limit. An empty episode title falls
    /// back to `fallback`, the download's own name, so nothing here needs translating.
    ///
    /// The extension comes from the feed's enclosure URL, so a hostile feed picks it. Only an audio or video
    /// extension survives; anything else (`.terminal`, `.fileloc`, `.app`, which a double-click in Finder
    /// would run or open) becomes `.mp3`, the same default the download uses for a URL with none.
    static func fileName(podcast: String?, episode: String?, fallback: String, fileExtension: String) -> String {
        let suffix = ".\(safeExtension(fileExtension))"
        let budget = 255 - suffix.utf8.count
        let show = clean(podcast)
        let title = clean(episode).isEmpty ? clean(fallback) : clean(episode)
        let name = show.isEmpty ? capped(title, bytes: budget)
            : "\(capped(show, bytes: budget / 2)) - \(capped(title, bytes: budget - budget / 2 - 3))"
        return name + suffix
    }

    private static func safeExtension(_ fileExtension: String) -> String {
        guard let type = UTType(filenameExtension: fileExtension),
              type.conforms(to: .audio) || type.conforms(to: .movie) else { return "mp3" }
        return fileExtension
    }

    private static func clean(_ text: String?) -> String {
        let flattened = (text ?? "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(flattened.drop { $0 == "." })
    }

    private static func capped(_ text: String, bytes: Int) -> String {
        var result = ""
        for character in text {
            guard result.utf8.count + String(character).utf8.count <= bytes else { break }
            result.append(character)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }
}

/// What an episode row hands the system when it is dragged: the private in-app token, and on the Mac
/// the downloaded audio file for Finder or another app.
///
/// The token is the only thing in-app drops read, and it stays inside this process (`EpisodeDragToken`).
/// The file is the audio the person downloaded, offered only when it exists; nothing else about the
/// episode, the feed or the account goes on the pasteboard.
nonisolated struct EpisodeDragPayload: Identifiable, Sendable, Transferable {
    let token: EpisodeDragToken
    let file: EpisodeFileExport?

    /// The token's: one drag, one identity, whichever representation a receiver reads.
    var id: UUID { token.id }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .episodeDrag) { payload in
            try JSONEncoder().encode(payload.token)
        }
        .visibility(.ownProcess)
        // The receiver gets its own copy (SentTransferredFile's default), so a drop can't move or
        // delete the download.
        FileRepresentation(exportedContentType: .audio) { payload in
            guard let file = payload.file else { throw CocoaError(.fileNoSuchFile) }
            return SentTransferredFile(file.source)
        }
        .suggestedFileName { $0.file?.fileName }
        .exportingCondition { $0.file != nil }
    }
}
