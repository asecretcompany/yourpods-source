import Foundation
import CryptoKit
import XCTest
@testable import YourPods

/// Shared helpers for tests that exercise `DownloadManager` against the real
/// `Documents/Downloads` directory.
///
/// `DownloadManager` derives its directory from
/// `FileManager.default.urls(for: .documentDirectory …)` at `init()`, before any
/// instance-level seam could be injected, so every test that constructs one
/// writes into the simulator's genuine Documents directory — a directory that
/// outlives the test run and is shared by every test in the process. Two
/// consequences, both of which this type exists to contain:
///
/// 1. **Tests must clean up after themselves.** `_pending.json` used to grow by
///    three entries on every Full run, forever (Bug T-9.6): the entries are
///    never resolved, so a later `resumePendingProtectedDownloads()` in an
///    unrelated test walks all of them.
/// 2. **Assertions must be scoped to the guids the test owns.** A test cannot
///    assume the file is empty — the app itself, and previous runs from before
///    the cleanup existed, may have left entries behind.
///
/// `purgeStaleArtifacts(withGuidPrefixes:)` handles (2)'s historical half: it
/// removes entries a *previous* run's tests created, which no `tearDown` added
/// today can reach retroactively.
enum DownloadsDirectoryTestSupport {

    // MARK: - Locations

    static var downloadsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    static var pendingURL: URL {
        downloadsDirectory.appendingPathComponent("_pending.json")
    }

    static var manifestURL: URL {
        downloadsDirectory.appendingPathComponent("_manifest.json")
    }

    static var sourcesURL: URL {
        downloadsDirectory.appendingPathComponent("_transcript_sources.json")
    }

    static var recordsURL: URL {
        downloadsDirectory.appendingPathComponent("_download_records.json")
    }

    static func sourceEntries() -> [String: DownloadSourceIdentity] {
        read([String: DownloadSourceIdentity].self, from: sourcesURL, describing: "_transcript_sources.json")
    }

    /// Strict isolated reader, also usable to assert corrupt fixture data throws.
    static func sourceEntries(in directory: URL) throws -> [String: DownloadSourceIdentity] {
        let url = directory.appendingPathComponent("_transcript_sources.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: DownloadSourceIdentity].self, from: Data(contentsOf: url))
    }

    /// Mirrors `DownloadManager.safeFilePrefix(for:)` — the SHA256-derived
    /// filename a completed download is stored under. Duplicated rather than
    /// exposed because a test that asks production code where it put the file
    /// cannot catch production code putting it somewhere it should not have.
    static func safeFilePrefix(for guid: String) -> String {
        SHA256.hash(data: Data(guid.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func downloadedFileURL(for guid: String, ext: String = "mp3") -> URL {
        downloadsDirectory.appendingPathComponent("\(safeFilePrefix(for: guid)).\(ext)")
    }

    // MARK: - Reading

    /// One `_pending.json` record. Mirrors `DownloadManager`'s private
    /// `PendingProtectedDownload`.
    ///
    /// This is NOT a credential guard, and an earlier version of this comment
    /// claimed it was: `JSONDecoder` ignores unknown keys, so an `authHeader`
    /// added to the production record would decode cleanly here and pass
    /// entirely unnoticed. The credential guard is
    /// `test_pendingProtectedDownload_neverPersistsTheCredential`, which
    /// raw-string-scans the written bytes — that one can actually fail.
    ///
    /// What mirroring the fields *does* buy is drift detection in the other
    /// direction: a field renamed or removed on the production record makes
    /// this decode throw, which `read(_:from:describing:)` reports rather than
    /// swallows.
    struct PendingEntry: Codable, Equatable {
        let audioUrl: String
        let podcastUrl: String
        let privacyMode: Bool
    }

    static func pendingEntries() -> [String: PendingEntry] {
        read([String: PendingEntry].self, from: pendingURL, describing: "_pending.json")
    }

    static func manifestEntries() -> [String: String] {
        read([String: String].self, from: manifestURL, describing: "_manifest.json")
    }

    /// Decode `url`, distinguishing "there is nothing there" from "there is
    /// something there and I could not read it".
    ///
    /// The distinction is the whole point. Both used to answer `[:]`, and the
    /// second answer is silently catastrophic for a test helper: every
    /// `XCTAssertNil(pendingEntries()[guid])` in the suite passes vacuously,
    /// `test_zzz_thisClassLeavesNoPendingResidue` passes vacuously, and
    /// `removeArtifacts(forGuids:)` becomes a no-op that reports success — all
    /// three at once, from one renamed field. An absent file is a legitimate
    /// answer (a clean simulator); an undecodable one is a defect, so it is
    /// reported as a test failure at the point of the read.
    private static func read<T: Decodable>(_ type: T.Type, from url: URL,
                                           describing name: String,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) -> T where T: ExpressibleByDictionaryLiteral {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            XCTFail(
                "\(name) exists (\(data.count) bytes) but could not be decoded: \(error). " +
                "Answering [:] here would make every pending/manifest assertion in the download " +
                "tests pass vacuously and turn removeArtifacts(forGuids:) into a silent no-op — " +
                "so this is reported instead. Most likely cause: the production record's shape " +
                "drifted from the mirror in this file.",
                file: file, line: line
            )
            return [:]
        }
    }

    /// The raw rows of `_download_records.json`, keyed by guid. Loud like the other readers: absent is `[:]`, and
    /// present but not a JSON object is a reported failure. Rows stay untyped so cleanup can strip a guid
    /// without agreeing with the production record on every field.
    private static func recordRows(file: StaticString = #filePath, line: UInt = #line) -> [String: Any] {
        guard let data = try? Data(contentsOf: recordsURL) else { return [:] }
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            XCTFail("_download_records.json exists (\(data.count) bytes) but is not a JSON object. Answering [:] " +
                    "here would make removeArtifacts a silent no-op that reports success.", file: file, line: line)
            return [:]
        }
        return rows
    }

    /// The guids that have a record row.
    static func recordGuids() -> Set<String> { Set(recordRows().keys) }

    // MARK: - Cleanup

    /// Remove every trace of the given guids: pending entries, manifest entries,
    /// record rows, and any file on disk they own. Safe to call for guids that were never
    /// written (the common case for a test that asserted a download was
    /// *rejected*).
    static func removeArtifacts(forGuids guids: [String]) {
        guard !guids.isEmpty else { return }
        let set = Set(guids)

        var sources = sourceEntries()
        let sourcesBefore = sources.count
        for guid in set { sources.removeValue(forKey: guid) }
        if sources.count != sourcesBefore { write(sources, to: sourcesURL) }

        var pending = pendingEntries()
        let pendingBefore = pending.count
        for guid in set { pending.removeValue(forKey: guid) }
        if pending.count != pendingBefore { write(pending, to: pendingURL) }

        var manifest = manifestEntries()
        let manifestBefore = manifest.count
        for guid in set {
            if let filename = manifest.removeValue(forKey: guid) {
                try? FileManager.default.removeItem(
                    at: downloadsDirectory.appendingPathComponent(filename))
            }
        }
        if manifest.count != manifestBefore { write(manifest, to: manifestURL) }

        var records = recordRows()
        let recordsBefore = records.count
        for guid in set { records.removeValue(forKey: guid) }
        if records.count != recordsBefore, let data = try? JSONSerialization.data(withJSONObject: records) {
            try? data.write(to: recordsURL, options: .atomic)
        }

        // Belt and braces: a rejected download must not have left a file behind
        // at all, and a test that wrote one directly never reached the manifest.
        for guid in set {
            try? FileManager.default.removeItem(at: downloadedFileURL(for: guid))
        }
    }

    /// Drop pending/manifest entries left by *earlier runs* of tests that use
    /// the given guid prefixes. Entries created before per-test cleanup existed
    /// are otherwise unreachable — nothing alive today knows their random
    /// suffixes — and they accumulate on the simulator forever.
    static func purgeStaleArtifacts(withGuidPrefixes prefixes: [String]) {
        let matches = { (guid: String) in prefixes.contains { guid.hasPrefix($0) } }
        let stale = Set(pendingEntries().keys.filter(matches))
            .union(manifestEntries().keys.filter(matches))
            .union(sourceEntries().keys.filter(matches))
            .union(recordGuids().filter(matches))
        removeArtifacts(forGuids: Array(stale))
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
