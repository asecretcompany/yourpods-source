import SwiftUI

@MainActor
protocol TranscriptToolsProviding: AnyObject, Sendable {
    var isMacUnlocked: Bool { get }
    var macUnlockRevision: UInt64 { get }
    func requestMacUnlock()
    func openTranscriptSearch()
    func openLiveCaptions()
}

extension TranscriptToolsProviding {
    var macUnlockRevision: UInt64 { 0 }
}

private struct TranscriptToolsKey: EnvironmentKey {
    static let defaultValue: (any TranscriptToolsProviding)? = nil
}

extension EnvironmentValues {
    var transcriptTools: (any TranscriptToolsProviding)? {
        get { self[TranscriptToolsKey.self] }
        set { self[TranscriptToolsKey.self] = newValue }
    }
}
