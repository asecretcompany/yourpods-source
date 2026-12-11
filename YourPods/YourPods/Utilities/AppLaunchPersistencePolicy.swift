import Foundation

/// Established before constructing services: native XCTest hosts never open live persistence.
struct AppLaunchPersistencePolicy: Sendable {
    let isMacTestHost: Bool
    let defaultsSuiteName: String?
    let downloadsDirectory: URL?
    let queueSnapshotURL: URL?
    var allowsLaunchWriters: Bool { !isMacTestHost }
    var queuePersistenceReadOnly: Bool { isMacTestHost }

    init(platform: SyncPlatform, isTestHost: Bool, temporaryRoot: URL = FileManager.default.temporaryDirectory) {
        isMacTestHost = platform == .mac && isTestHost
        if isMacTestHost {
            let identity = UUID().uuidString
            let root = temporaryRoot.appendingPathComponent("YourPodsMacTestHost-\(identity)", isDirectory: true)
            defaultsSuiteName = "com.yourpods.mac-test-host.\(identity)"
            downloadsDirectory = root.appendingPathComponent("Downloads", isDirectory: true)
            queueSnapshotURL = root.appendingPathComponent("Playback/queue-v1.json")
        } else {
            defaultsSuiteName = nil
            downloadsDirectory = nil
            queueSnapshotURL = nil
        }
    }

    enum IsolationError: Error { case defaultsUnavailable }

    func makeDefaults(isolated: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) },
                      live: () -> UserDefaults = { .standard }) throws -> UserDefaults {
        guard isMacTestHost else { return live() }
        guard let suite = defaultsSuiteName, let defaults = isolated(suite) else {
            throw IsolationError.defaultsUnavailable
        }
        return defaults
    }

    /// Called only for XCTest managers without explicitly injected defaults. Refuse an
    /// unsafe test launch instead of falling back to the listener's standard domain.
    static func makeIsolatedAudioTestDefaults() -> UserDefaults {
        do {
            return try AppLaunchPersistencePolicy(platform: .mac, isTestHost: true).makeDefaults()
        } catch {
            NSLog("Cannot isolate audio test persistence: %@", String(describing: error))
            exit(EXIT_FAILURE)
        }
    }

    func openContainer<Container>(inMemory: () throws -> Container,
                                  durable: () throws -> Container) rethrows -> Container {
        if isMacTestHost { return try inMemory() }
        return try durable()
    }

    func performLaunchWrites(_ operation: () -> Void) {
        guard allowsLaunchWriters else { return }
        operation()
    }
}
