import SQLite3
import SwiftData
import XCTest
@testable import YourPods

/// Pins the one promise `ReleasedSwiftDataStore` makes: when `create` returns, no
/// connection is left on the file, so a raw connection can take an exclusive lock
/// at once — with no busy timeout, exactly as the store-health tests do.
@MainActor
final class ReleasedSwiftDataStoreTests: XCTestCase {

    /// Repeated because the leak it guards against was intermittent: the container
    /// outlived its pool in roughly one run in four, and blocked the lock in one in ten.
    func test_create_leavesNoLiveConnection_soARawExclusiveLockSucceedsAtOnce() throws {
        for attempt in 1...40 {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let storeURL = tempDir.appendingPathComponent("default.store")

            try ReleasedSwiftDataStore.create(at: storeURL) { ctx in
                let probe = Podcast(url: "__released_store__", title: "Test")
                ctx.insert(probe)
                try ctx.save()
                ctx.delete(probe)
                try ctx.save()
            }

            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil), SQLITE_OK)
            let rc = sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil)
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            sqlite3_close(db)
            guard rc == SQLITE_OK else {
                return XCTFail("attempt \(attempt): BEGIN EXCLUSIVE returned \(rc) — a connection outlived create()")
            }
        }
    }
}
