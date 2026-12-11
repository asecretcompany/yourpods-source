import XCTest
@testable import YourPods

/// Cleanup for legacy migration fixtures and account-scoped removal holds. Ordinary
/// AudioManager tests now own private defaults and a temporary real queue store; tests
/// that exercise a relaunch use AudioPersistenceFixture below and await its receipts.
extension XCTestCase {

    func clearAudioPersistenceDefaults() {
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime",
                    "savedHeardSinceStart", "savedLeftByNext"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        // The learned Pro queue state's owner (audit 03.3): left behind, it would reset a later class's seeded queue state.
        UserDefaults.standard.removeObject(forKey: PlayerManager.proQueueStateAccountKey)
        // The Up Next removal hold-out is saved under one `UserDefaults.standard` key per owner, and any listener removal on
        // a player with a settings manager writes one that outlives the run on the simulator: sweep the whole prefix.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(QueueRemovalHoldout.defaultsKeyPrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// A real on-disk queue and private legacy defaults for persistence tests.
@MainActor
final class AudioPersistenceFixture {
    let defaults: UserDefaults
    let fileURL: URL
    private let suiteName: String
    private let directory: URL

    init() throws {
        suiteName = "AudioPersistenceTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("queue-v1.json")
    }

    func makeManager() async throws -> AudioManager {
        let store = QueueSnapshotStore(fileURL: fileURL, legacy: QueueLegacyState(capturing: defaults))
        let manager = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        try await manager.awaitQueueRestoration()
        return manager
    }

    func cleanUp() throws {
        defaults.removePersistentDomain(forName: suiteName)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}
