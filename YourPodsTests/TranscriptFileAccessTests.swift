import XCTest
@testable import YourPods

@MainActor
final class TranscriptFileAccessTests: XCTestCase {
    func test_removeStagingFiles_removesOnlyStagingFiles_andCreatesNothing() async throws {
        try await withTemporaryDirectory { root in
            let directory = root.appendingPathComponent("records")
            let adapter = SystemTranscriptFileAccess()
            let none = await adapter.removeStagingFiles(in: directory)
            XCTAssertEqual(none, 0)
            let exists = await Task.detached { FileManager.default.fileExists(atPath: directory.path) }.value
            XCTAssertFalse(exists, "a missing directory is not created")
            for name in ["one.json", ".transcript-0B3F.tmp", ".transcript-77AA.tmp", "notes.tmp", ".transcript-keep.json"] {
                try await seed(Data("x".utf8), at: directory.appendingPathComponent(name))
            }
            let removed = await adapter.removeStagingFiles(in: directory)
            XCTAssertEqual(removed, 2)
            let left = try await rawEntries(directory).map(\.lastPathComponent).sorted()
            XCTAssertEqual(left, [".transcript-keep.json", "notes.tmp", "one.json"])
        }
    }

    func test_atomicWriter_createsDirectoryOverwritesAndReadsCompleteBytes() async throws {
        try await withTemporaryDirectory { root in
            let directory = root.appendingPathComponent("nested/transcripts")
            let url = directory.appendingPathComponent("record.json")
            let adapter = SystemTranscriptFileAccess()
            let absent = try await adapter.read(url)
            XCTAssertNil(absent)
            let initial = Data("old complete bytes".utf8)
            let replacement = Data(repeating: 0x7A, count: 131_072)
            try await adapter.writeAtomically(initial, to: url)
            let first = try await adapter.read(url)
            XCTAssertEqual(first, initial)
            try await adapter.writeAtomically(replacement, to: url)
            let final = try await adapter.read(url)
            XCTAssertEqual(final, replacement)
            let entries = try await rawEntries(directory)
            XCTAssertEqual(entries.map(\.lastPathComponent), ["record.json"], "A completed write leaves no staging file")
        }
    }

    func test_listJSONFiles_filtersOtherFilesAndDoesNotCreateMissingDirectory() async throws {
        try await withTemporaryDirectory { root in
            let directory = root.appendingPathComponent("records")
            let adapter = SystemTranscriptFileAccess()
            let missing = try await adapter.listJSONFiles(in: directory)
            XCTAssertTrue(missing.isEmpty)
            let exists = await Task.detached { FileManager.default.fileExists(atPath: directory.path) }.value
            XCTAssertFalse(exists)
            try await seed(Data("one".utf8), at: directory.appendingPathComponent("one.json"))
            try await seed(Data("notes".utf8), at: directory.appendingPathComponent("notes.txt"))
            let files = try await adapter.listJSONFiles(in: directory)
            XCTAssertEqual(files.map(\.lastPathComponent), ["one.json"])
        }
    }

    func test_precommitCancellationAndError_preserveOldBytesAndCleanStaging() async throws {
        let cases: [(cancel: Bool, hasPrevious: Bool)] = [(false, false), (false, true), (true, false), (true, true)]
        for row in cases {
            try await withTemporaryDirectory { root in
                let url = root.appendingPathComponent("record.json")
                let old = Data("previous complete record".utf8)
                if row.hasPrevious { try await seed(old, at: url) }
                let observed = PrecommitObservation()
                let adapter = SystemTranscriptFileAccess(beforeCommit: {
                    await observed.markReached(onMainThread: snapshotMainThread())
                    if row.cancel { withUnsafeCurrentTask { $0?.cancel() } }
                    else { throw FixtureError.precommitFailed }
                })
                // Isolate intentional hook cancellation from the enclosing XCTest task and later rows.
                let operation = Task { try await adapter.writeAtomically(Data("replacement".utf8), to: url) }
                switch await operation.result {
                case .success:
                    XCTFail("Precommit failure must propagate")
                case .failure(let error):
                    XCTAssertEqual(error is CancellationError, row.cancel)
                }
                let reached = await observed.reached
                let wasMainThread = await observed.wasMainThread
                XCTAssertTrue(reached, "The real staging-to-commit boundary must execute")
                XCTAssertFalse(wasMainThread, "Staging and commit run off the main thread")
                let final = try await rawRead(url)
                XCTAssertEqual(final, row.hasPrevious ? old : nil)
                let entries = try await rawEntries(root)
                XCTAssertEqual(entries.map(\.lastPathComponent), row.hasPrevious ? ["record.json"] : [])
            }
        }
    }

    func test_externalCancellationDuringPrecommit_propagatesToWorkerAndPreventsCommit() async throws {
        try await withTemporaryDirectory { root in
            let url = root.appendingPathComponent("record.json")
            let old = Data("previous complete record".utf8)
            try await seed(old, at: url)
            let entered = expectation(description: "real adapter reached precommit")
            let barrier = PrecommitBarrier()
            let adapter = SystemTranscriptFileAccess(beforeCommit: {
                entered.fulfill()
                await barrier.wait()
            })
            let operation = Task {
                do { try await adapter.writeAtomically(Data("replacement".utf8), to: url); return false }
                catch is CancellationError { return true }
                catch { return false }
            }
            await fulfillment(of: [entered], timeout: 1)
            operation.cancel()
            await barrier.release()
            let cancelled = await operation.value
            XCTAssertTrue(cancelled, "Cancelling the caller must cancel the adapter operation")
            let final = try await rawRead(url)
            XCTAssertEqual(final, old)
            let entries = try await rawEntries(root)
            XCTAssertEqual(entries.map(\.lastPathComponent), ["record.json"])
        }
    }

    func test_initialCancellation_leavesNoDirectoryOrFinalFile() async throws {
        try await withTemporaryDirectory { root in
            let directory = root.appendingPathComponent("not-created")
            let url = directory.appendingPathComponent("record.json")
            let adapter = SystemTranscriptFileAccess()
            let operation = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                do { try await adapter.writeAtomically(Data("record".utf8), to: url); return false }
                catch is CancellationError { return true }
                catch { return false }
            }
            let cancelled = await operation.value
            XCTAssertTrue(cancelled)
            let exists = await Task.detached { FileManager.default.fileExists(atPath: directory.path) }.value
            XCTAssertFalse(exists)
        }
    }

    func test_readAndListingFailures_areRecoverableErrorsInsteadOfAbsence() async throws {
        try await withTemporaryDirectory { root in
            let url = root.appendingPathComponent("plain-file")
            try await seed(Data("file".utf8), at: url)
            let adapter = SystemTranscriptFileAccess()
            do { _ = try await adapter.listJSONFiles(in: url); XCTFail("A file cannot be enumerated as a directory") }
            catch is CancellationError { XCTFail("I/O failures must remain distinguishable") }
            catch {}
            do { _ = try await adapter.read(root); XCTFail("A directory is not a readable record") }
            catch is CancellationError { XCTFail("I/O failures must remain distinguishable") }
            catch {}
        }
    }

    private enum FixtureError: Error { case precommitFailed }

    private func withTemporaryDirectory(_ body: @MainActor (URL) async throws -> Void) async throws {
        let root = try await Task.detached {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptFileAccessTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return root
        }.value
        do { try await body(root) }
        catch {
            try await Task.detached { try FileManager.default.removeItem(at: root) }.value
            throw error
        }
        try await Task.detached { try FileManager.default.removeItem(at: root) }.value
    }

    private func seed(_ data: Data, at url: URL) async throws {
        try await Task.detached {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }.value
    }

    private func rawRead(_ url: URL) async throws -> Data? {
        try await Task.detached {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        }.value
    }

    private func rawEntries(_ url: URL) async throws -> [URL] {
        try await Task.detached {
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
        }.value
    }
}

private actor PrecommitObservation {
    private(set) var reached = false
    private(set) var wasMainThread = false
    func markReached(onMainThread: Bool) { reached = true; wasMainThread = onMainThread }
}

private actor PrecommitBarrier {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private nonisolated func snapshotMainThread() -> Bool { Thread.isMainThread }
