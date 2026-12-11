import SwiftUI

#if os(iOS)
/// Bootstraps the transcript composition at the root of the iOS scene: the saved-transcript store and the publisher indexer are
/// ready before a reader opens or a verified download asks for them. The Mac does the same in its own scene chain.
/// It also presents Transcript Search when the Library menu asks for it.
struct IOSTranscriptRootHost: ViewModifier {
    let composition: MacTranscriptUIComposition
    @Bindable var tools: IOSTranscriptTools
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager

    init(composition: MacTranscriptUIComposition, tools: IOSTranscriptTools) {
        self.composition = composition
        self.tools = tools
    }

    func body(content: Content) -> some View {
        content
            // Before the tools line, so the sheet inherits them.
            .sheet(isPresented: $tools.isSearchPresented) {
                TranscriptSearchSheet()
                    .environment(playerManager)
                    .environment(downloadManager)
            }
            .environment(\.transcriptTools, tools)
            .task { await composition.bootstrapIfNeeded() }
    }
}
#endif
