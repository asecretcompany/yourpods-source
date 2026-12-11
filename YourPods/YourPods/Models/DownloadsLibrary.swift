import Foundation

/// Splits the device's downloads into what the Downloads screen draws.
///
/// - `libraryGuids`: downloads of a library episode, drawn from `Episode` rows as before.
/// - `notSubscribed`: downloads with a record but no library episode. These are shows the user
///   doesn't follow, or followed until they unsubscribed and kept the downloads.
/// - `unknownGuids`: downloads nothing can name. Only these are "unknown files".
struct DownloadsLibrary: Equatable {
    let libraryGuids: Set<String>
    let notSubscribed: [DownloadRecord]
    let unknownGuids: [String]

    static func make(downloadedGuids: Set<String>, libraryGuids: Set<String>,
                     records: [String: DownloadRecord]) -> DownloadsLibrary {
        let library = downloadedGuids.intersection(libraryGuids)
        let rest = downloadedGuids.subtracting(library)
        return DownloadsLibrary(
            libraryGuids: library,
            notSubscribed: rest.compactMap { records[$0] }.sorted { $0.guid < $1.guid },
            unknownGuids: rest.filter { records[$0] == nil }.sorted())
    }
}
