import SQLite3
import SwiftData
import XCTest
@testable import YourPods

/// Creates a real SwiftData store on disk for tests that then open the same file
/// with the raw sqlite3 API — `StoreHealthProbe`'s preflight, the raw write
/// probes, and tests that hold their own lock on the file.
///
/// Those tests used to build the store inside an `autoreleasepool` and assume Core
/// Data was off the file when the pool drained. It was not, reliably, for two
/// reasons measured on the simulator:
///
/// 1. SwiftData's main context can keep the container alive until the main run
///    loop next turns — still alive after the pool in 21 of 80 runs.
/// 2. Even once the container is deallocated, Core Data closes its SQLite
///    connection asynchronously, up to ~18 ms later — 12 of 240 stores still had
///    it open.
///
/// A raw connection opened in either window got `SQLITE_BUSY` — on the test's own
/// `BEGIN EXCLUSIVE`, or on the preflight's `PRAGMA quick_check`. That is the
/// "StoreHealth SQLite flake": it failed in isolation as well as under load, on a
/// fresh temp file no other test could touch. `create` returns only after both
/// windows have closed.
@MainActor
enum ReleasedSwiftDataStore {

    /// Creates the store at `url`, lets `populate` write through a main context,
    /// and returns once the container is gone and no connection is left on the file.
    static func create(
        at url: URL,
        file: StaticString = #filePath,
        line: UInt = #line,
        populate: (ModelContext) throws -> Void
    ) throws {
        let schema = Schema([Podcast.self, Episode.self])
        let config = ModelConfiguration(schema: schema, url: url)
        weak var released: ModelContainer?
        try autoreleasepool {
            let container = try ModelContainer(for: schema, configurations: [config])
            released = container
            try populate(container.mainContext)
        }

        // Poll, turning the main run loop so SwiftData can let go of the container.
        let deadline = Date().addingTimeInterval(5)
        while (released != nil || !noConnectionIsOpen(on: url)) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        if released != nil {
            XCTFail("ModelContainer for \(url.lastPathComponent) still alive 5s after release", file: file, line: line)
        } else if !noConnectionIsOpen(on: url) {
            XCTFail("Core Data still has \(url.lastPathComponent) open 5s after its container was released", file: file, line: line)
        }
    }

    /// True when this process can take the file's exclusive lock in exclusive
    /// locking mode — the strictest lock SQLite offers, which Core Data's closing
    /// connection blocks. Measured over 240 stores: it was busy in exactly the cases
    /// where the tests' own `BEGIN EXCLUSIVE` got `SQLITE_BUSY`, and never reported
    /// free while that lock was busy.
    ///
    /// `PERSIST_WAL` keeps this connection's own close from deleting the WAL file,
    /// which Core Data leaves in place and some tests inspect.
    private static func noConnectionIsOpen(on url: URL) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return false
        }
        defer { sqlite3_close(db) }
        var persistWAL: Int32 = 1
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persistWAL)
        sqlite3_exec(db, "PRAGMA locking_mode=EXCLUSIVE", nil, nil, nil)
        guard sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else { return false }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        return true
    }
}
