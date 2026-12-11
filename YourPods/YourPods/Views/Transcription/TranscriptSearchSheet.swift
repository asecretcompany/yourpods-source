import SwiftUI
import os

#if os(iOS)
/// Transcript Search on iPhone and iPad: the Mac's search view, presented as a page sheet from the Library menu or a reader's
/// Tools menu. It searches only transcripts already saved on the device.
struct TranscriptSearchSheet: View {
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")

    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(DownloadManager.self) private var downloadManager

    var body: some View {
        Group {
            if let composition = transcriptPresentation as? MacTranscriptUIComposition,
               let checkedSources = composition.checkedSources {
                TranscriptLibrarySearchView(composition: composition,
                    sourceMetadata: downloadManager.sourceMetadataStore,
                    episodeResolver: composition.episodeResolver,
                    checkedSources: checkedSources)
            } else {
                Text(String(localized: "transcript.search.loadFailed", defaultValue: "Saved transcripts could not be loaded. Try again."))
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { Self.logger.error("Transcript Search opened without the saved-transcript composition") }
            }
        }
        .presentationSizing(.page)
    }
}
#endif
