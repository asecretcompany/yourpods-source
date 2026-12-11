import XCTest
@testable import YourPods

/// Launch-time store recovery — `YourPodsApp.openStore`, the function `init`
/// calls to open the SwiftData store before any view exists.
///
/// A 26.9.0 TestFlight build crashed in `YourPodsApp.init` 129 ms into a
/// background launch. The store could not be opened, launch deleted it, the
/// retry failed as well, and `fatalError` ran. The 26.8.0 release
/// notes had already promised that launch deletes the store only when it is
/// provably corrupt and readable; the helpers for that were written and
/// tested, but `init` never called them. These tests drive the decision
/// through the function `init` calls, recording every side effect in order.
final class StoreOpenRecoveryTests: XCTestCase {

    // MARK: - Fixtures

    /// Stands in for `ModelContainer`, which the decision never inspects.
    private struct FakeContainer {}

    private struct UnscriptedContainerAttempt: Error {}

    /// Core Data's "store was created by an incompatible model" — the one
    /// failure that deleting and recreating the store actually fixes.
    private static let migrationError = NSError(domain: NSCocoaErrorDomain, code: 134100)

    /// Disk full, as Core Data wraps it. Deleting the library fixes nothing.
    private static let diskFullError = NSError(
        domain: NSCocoaErrorDomain,
        code: NSFileWriteOutOfSpaceError,
        userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 28)]
    )

    /// SQLite's authorization error, as Core Data reports a store file it
    /// cannot read. `classifyContainerCreationError` does not recognise it,
    /// so only the readability check stands between it and a deleted library.
    private static let unreadableStoreError = NSError(domain: "NSSQLiteErrorDomain", code: 23)

    private final class Recorder {
        var events: [String] = []
        var containerAttempts: [Result<FakeContainer, Error>]

        init(containerAttempts: [Result<FakeContainer, Error>]) {
            self.containerAttempts = containerAttempts
        }
    }

    /// Run `openStore` with scripted inputs. Returns whether it produced a
    /// container, and every side effect in the order it happened.
    @MainActor
    private func runOpenStore(
        readable: Bool,
        verdict: StoreHealthVerdict,
        containerAttempts: [Result<FakeContainer, Error>]
    ) -> (opened: Bool, events: [String]) {
        let recorder = Recorder(containerAttempts: containerAttempts)
        let result = YourPodsApp.openStore(
            storeIsReadable: { readable },
            preflightVerdict: {
                recorder.events.append("preflight")
                return verdict
            },
            makeContainer: { () throws -> FakeContainer in
                recorder.events.append("makeContainer")
                guard !recorder.containerAttempts.isEmpty else { throw UnscriptedContainerAttempt() }
                return try recorder.containerAttempts.removeFirst().get()
            },
            deleteStore: { recorder.events.append("deleteStore") },
            clearSyncState: { recorder.events.append("clearSyncState") }
        )
        if case .success = result { return (true, recorder.events) }
        return (false, recorder.events)
    }

    // MARK: - The TestFlight launch crash

    /// Scenario: iOS launches the app in the background before the phone has
    /// been unlocked since a restart. The store's bytes cannot be read, so
    /// SwiftData cannot open it. Launch must give up without touching the
    /// store or the sync state; the first launch after unlocking opens the
    /// library as it was.
    @MainActor
    func test_Scenario_backgroundLaunchWithAnUnreadableStore_leavesTheLibraryInPlace() {
        let run = runOpenStore(
            readable: false,
            verdict: .indeterminate(reason: "open: sqlite3 error 23"),
            containerAttempts: [.failure(Self.unreadableStoreError)]
        )

        XCTAssertFalse(run.opened)
        XCTAssertEqual(run.events, ["makeContainer"],
                       "An unreadable store must not be probed, deleted, or have its sync state cleared")
    }

    // MARK: - When launch may delete the store

    /// Launch deletes the store only when it is readable AND either the
    /// preflight proves corruption or SwiftData reports a migration or
    /// corruption error. Every other failure keeps the library.
    @MainActor
    func test_openStore_deletesOnlyAReadableStoreThatIsCorruptOrUnmigratable() {
        let opens: Result<FakeContainer, Error> = .success(FakeContainer())
        let migrationFails: Result<FakeContainer, Error> = .failure(Self.migrationError)
        let diskFull: Result<FakeContainer, Error> = .failure(Self.diskFullError)
        let corrupt = StoreHealthVerdict.corrupt(reason: "quick_check returned: page 3 is never used")

        let cases: [(name: String, readable: Bool, verdict: StoreHealthVerdict,
                     attempts: [Result<FakeContainer, Error>], opened: Bool, events: [String])] = [
            ("a healthy store opens untouched",
             true, .healthy, [opens],
             true, ["preflight", "makeContainer"]),
            ("a corrupt readable store is deleted before opening",
             true, corrupt, [opens],
             true, ["preflight", "deleteStore", "clearSyncState", "makeContainer"]),
            ("an inconclusive preflight keeps the store",
             true, .indeterminate(reason: "step quick_check: sqlite3 error 5"), [opens],
             true, ["preflight", "makeContainer"]),
            ("an unreadable store is neither probed nor deleted",
             false, corrupt, [opens],
             true, ["makeContainer"]),
            ("a migration failure on a readable store deletes once and opens on retry",
             true, .healthy, [migrationFails, opens],
             true, ["preflight", "makeContainer", "deleteStore", "clearSyncState", "makeContainer"]),
            ("a migration failure that survives the reset deletes once, then gives up",
             true, .healthy, [migrationFails, migrationFails],
             false, ["preflight", "makeContainer", "deleteStore", "clearSyncState", "makeContainer"]),
            ("a full disk keeps the store and gives up",
             true, .healthy, [diskFull],
             false, ["preflight", "makeContainer"]),
            ("a migration failure on an unreadable store keeps it",
             false, .healthy, [migrationFails],
             false, ["makeContainer"]),
        ]

        for c in cases {
            let run = runOpenStore(readable: c.readable, verdict: c.verdict, containerAttempts: c.attempts)
            XCTAssertEqual(run.opened, c.opened, c.name)
            XCTAssertEqual(run.events, c.events, c.name)
        }
    }

    // MARK: - Is the store readable right now?

    func test_storeIsReadable_reportsWhetherTheStoreBytesCanBeRead() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreOpenRecoveryTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let header = Data("SQLite format 3\0".utf8)

        let missing = dir.appendingPathComponent("missing.store")
        XCTAssertTrue(StoreHealthProbe.storeIsReadable(storeURL: missing),
                      "No store yet: nothing to protect, and launch must be free to create one")

        let readable = dir.appendingPathComponent("readable.store")
        try header.write(to: readable)
        XCTAssertTrue(StoreHealthProbe.storeIsReadable(storeURL: readable))

        let unreadable = dir.appendingPathComponent("unreadable.store")
        try header.write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }
        XCTAssertFalse(StoreHealthProbe.storeIsReadable(storeURL: unreadable),
                       "A store whose bytes cannot be read, as under data protection before first unlock, must report unreadable")
    }

    // MARK: - Recovery keeps the bytes (move-aside)

    @MainActor   // `setStoreAside` logs through the App type's static logger, like `openStore`
    func test_storeRecovery_setsTheStoreAside_keepsTheFirstSetAndTheNewestTwo_evenWhenTheClockGoesBack() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoreOpenRecoveryTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = dir.appendingPathComponent("default.store")
        let suffixes = ["", "-wal", "-shm"]
        func setAside(at clock: Int64) throws -> Int64 {
            let before = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
            for s in suffixes { try Data("\(clock)\(s)".utf8).write(to: URL(fileURLWithPath: store.path + s)) }
            YourPodsApp.setStoreAside(storeURL: store, now: Date(timeIntervalSince1970: TimeInterval(clock) / 1000))
            let added = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)).subtracting(before)
                .filter { $0.hasPrefix("default.store.corrupt-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
            let stamp = try XCTUnwrap(added.first.flatMap { Int64($0.dropFirst("default.store.corrupt-".count)) },
                                      "one new set for clock \(clock): \(added)")
            for s in suffixes {
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.path + s), "nothing left for SwiftData: \(s)")
                let aside = URL(fileURLWithPath: store.path + ".corrupt-\(stamp)" + s)
                XCTAssertEqual(try? Data(contentsOf: aside), Data("\(clock)\(s)".utf8), "\(clock)\(s) kept byte for byte")
            }
            return stamp
        }
        func kept() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("default.store.corrupt-") })
        }
        func sets(_ stamps: [Int64]) -> Set<String> {
            Set(stamps.flatMap { st in suffixes.map { "default.store.corrupt-\(st)\($0)" } })
        }

        // Launch 1 sets the real library aside and its retry fails; each later launch sets aside a fresh store.
        let library = try setAside(at: 1_800_000_000_000)
        XCTAssertEqual(library, 1_800_000_000_000)
        let second = try setAside(at: 1_800_000_100_000)
        let third = try setAside(at: 1_800_000_200_000)
        XCTAssertEqual(try kept(), sets([library, second, third]))
        let fourth = try setAside(at: 1_800_000_300_000)
        XCTAssertEqual(try kept(), sets([library, third, fourth]), "the first set (the real library) is never pruned")

        // A clock set back must not make a new set look older than the library.
        let backwards = try setAside(at: 1_700_000_000_000)
        XCTAssertGreaterThan(backwards, fourth, "set-aside order survives a clock that went back")
        XCTAssertEqual(try kept(), sets([library, fourth, backwards]))
    }
}
