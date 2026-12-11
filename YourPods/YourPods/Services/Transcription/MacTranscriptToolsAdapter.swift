import Foundation

@MainActor
final class MacTranscriptToolsAdapter: TranscriptToolsProviding {
    private let unlocked: @MainActor () -> Bool
    private let requestUnlock: @MainActor () -> Void
    private let openSearch: @MainActor () -> Void
    private let openCaptions: @MainActor () -> Void
    private let unlockRevision: @MainActor () -> UInt64
    var isMacUnlocked: Bool { unlocked() }
    var macUnlockRevision: UInt64 { unlockRevision() }
    init(isMacUnlocked: @escaping @MainActor () -> Bool,
         requestMacUnlock: @escaping @MainActor () -> Void,
         openTranscriptSearch: @escaping @MainActor () -> Void,
         openLiveCaptions: @escaping @MainActor () -> Void,
         macUnlockRevision: @escaping @MainActor () -> UInt64 = { 0 }) {
        unlocked = isMacUnlocked
        requestUnlock = requestMacUnlock
        openSearch = openTranscriptSearch
        openCaptions = openLiveCaptions
        unlockRevision = macUnlockRevision
    }
    func requestMacUnlock() { requestUnlock() }
    func openTranscriptSearch() { openSearch() }
    func openLiveCaptions() { openCaptions() }
}
