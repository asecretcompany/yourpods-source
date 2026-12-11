#if os(iOS)
import Observation
import os

/// On iPhone and iPad, transcript export and search are free (R1).
@Observable @MainActor
final class IOSTranscriptTools: TranscriptToolsProviding {
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")

    var isSearchPresented = false
    var isMacUnlocked: Bool { true }

    func requestMacUnlock() {}
    func openTranscriptSearch() { isSearchPresented = true }
    func openLiveCaptions() {
        Self.logger.debug("Live Captions is only available on Mac")
    }
}
#endif
