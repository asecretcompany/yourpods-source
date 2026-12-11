// YourPodsTests/TranslationLibraryTests.swift
import XCTest
@testable import YourPods

@MainActor
final class TranslationLibraryTests: XCTestCase {
    private let feed = "https://example.com/feed.xml"
    private let audio = "https://cdn.example.com/412.mp3"
    private var directory: URL!
    private var binding: String?
    private var blocked = false            // SettingsManager.proSyncWritesBlocked in the app
    private var clock = Date(timeIntervalSince1970: 1_792_173_731)

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TranslationLibraryTests-\(UUID().uuidString)")
        binding = nil; blocked = false
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeLibrary(store: TranslationRecordStore? = nil) -> TranslationLibrary {
        TranslationLibrary(store: store ?? TranslationRecordStore(directory: directory), activeBinding: { [unowned self] in self.binding },
                           proWritesBlocked: { [unowned self] in self.blocked }, now: { [unowned self] in self.clock })
    }
    private func ref(guid: String? = "ep-412", audio: String? = nil) throws -> TranslationEpisodeRef {
        try XCTUnwrap(TranslationEpisodeRef(feedUrl: feed, guid: guid, audioUrl: audio ?? self.audio))
    }
    private func record(_ title: String, guid: String? = "ep-412", lang: String = "nl", at stamp: String? = "2026-10-16T18:02:11.000Z") -> TranslationRecord {
        TranslationRecord(feedUrl: feed, guid: guid, enclosureUrl: audio, kind: .translation, lang: lang, updatedAt: stamp, text: TranslationText(title: title))
    }
    private func all() async -> [StoredTranslation] { await TranslationRecordStore(directory: directory).all() }
    /// A record file that cannot be read because of its mode (000): the permission kind of read error (`EACCES`, Cocoa
    /// `fileReadNoPermission`) that data protection gives before first unlock.
    @discardableResult
    private func makeLockedFile(_ name: String = "locked.json") throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        return url
    }
    private func unlock(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }
    /// A store that re-reads at every call and never gives up, for tests that need the unloaded state to last.
    private func patientStore() -> TranslationRecordStore {
        TranslationRecordStore(directory: directory, retryInterval: 0, maxReadAttempts: 1_000)
    }

    // MARK: Binding

    func test_save_withAProProfile_isBoundAndWaitsToGoUp_withoutOne_isLocal() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("A"))
        let boundStored = await library.record(for: try ref(), kind: .translation, lang: "nl")
        let bound = try XCTUnwrap(boundStored)
        XCTAssertEqual(bound.binding, "pro-1"); XCTAssertTrue(bound.dirty)
        binding = nil
        await library.save(record("B", lang: "de"))
        let localStored = await library.record(for: try ref(), kind: .translation, lang: "de")
        let local = try XCTUnwrap(localStored)
        XCTAssertNil(local.binding); XCTAssertFalse(local.dirty, "nothing goes up without a Pro profile")
    }

    func test_record_isVisibleOnlyToItsOwnProfile_orToEveryProfileWhenLocal() async throws {
        let library = makeLibrary()
        binding = "pro-1"; await library.save(record("Mine on pro-1"))
        binding = "pro-2"
        let fromOther = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertNil(fromOther, "another profile's record is never shown here")
        binding = nil; await library.save(record("Local", lang: "de"))
        binding = "pro-2"
        let local = await library.record(for: try ref(), kind: .translation, lang: "de")
        XCTAssertEqual(local?.record.text?.title, "Local")
    }

    func test_record_findsAnEnclosureOnlyRecord_fromAnEpisodeThatKnowsItsGuid() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.applyPulled([record("From another device", guid: nil)], binding: "pro-1")
        let found = await library.record(for: try ref(guid: "ep-412"), kind: .translation, lang: "nl")
        XCTAssertEqual(found?.record.text?.title, "From another device")
    }

    /// Beside a guid the server drops an enclosure over 1,024 bytes and replies with none.
    func test_EDGE_aGuidOnlyRecord_isFound_fromAnEpisodeWithALongEnclosure() async throws {
        let long = "https://cdn.example.com/" + String(repeating: "a", count: 2_000) + ".mp3"
        let library = makeLibrary()
        binding = "pro-1"
        var pulled = record("Guid only"); pulled.enclosureUrl = nil
        await library.applyPulled([pulled], binding: "pro-1")
        let found = await library.record(for: try ref(guid: "ep-412", audio: long), kind: .translation, lang: "nl")
        XCTAssertEqual(found?.record.text?.title, "Guid only")
    }

    func test_adoptUnbound_movesThisEpisodesLocalRecords_toTheActiveProProfile_andMarksThemToGoUp() async throws {
        let library = makeLibrary()
        await library.save(record("Made in Vault"))
        binding = "pro-1"
        await library.adoptUnbound(for: try ref())
        let adoptedStored = await library.record(for: try ref(), kind: .translation, lang: "nl")
        let adopted = try XCTUnwrap(adoptedStored)
        XCTAssertEqual(adopted.binding, "pro-1"); XCTAssertTrue(adopted.dirty)
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(pending.map(\.record.text?.title), ["Made in Vault"])
    }

    func test_EDGE_adoptUnbound_withNoProProfile_doesNothing() async throws {
        let library = makeLibrary()
        await library.save(record("Local"))
        await library.adoptUnbound(for: try ref())
        let stored = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(stored?.record.text?.title, "Local", "the local record is still there")   // control: a stub that stores nothing fails here
        XCTAssertNil(stored?.binding)
    }

    /// Every pushed item carries `updatedAt`. A pulled row can arrive without one, and kept local after its
    /// profile went, it would join a new profile with none.
    func test_adoptUnbound_stampsARecordThatHasNoUpdatedAt_onlyWhenItGoesUpAsDirty() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.applyPulled([record("Never stamped", at: nil)], binding: "pro-1")
        await library.releaseAll(boundTo: "pro-1", keepingPushed: true)
        binding = nil
        let keptRecord = await library.record(for: try ref(), kind: .translation, lang: "nl")
        let kept = try XCTUnwrap(keptRecord)
        XCTAssertNil(kept.record.updatedAt, "kept local, clean: nothing goes up, so nothing is stamped")
        binding = "pro-2"
        await library.adoptUnbound(for: try ref())
        let pending = await library.pending(binding: "pro-2")
        XCTAssertEqual(pending.map(\.record.updatedAt), [TranslationClock.stamp(clock)], "stamped as it joins the profile dirty")
    }

    // MARK: The Sync tier and a lapsed Pro (`.yourpodsPro` is both tiers)

    func test_save_whileProWritesAreBlocked_isLocal_andJoinsOnlyWhenOpenedUnderPro() async throws {
        let library = makeLibrary()
        binding = "pro-1"; blocked = true
        await library.save(record("Made on the Sync tier"))
        await library.adoptUnbound(for: try ref())                         // the sheet opens while still blocked
        let storedRecord = await library.record(for: try ref(), kind: .translation, lang: "nl")
        let stored = try XCTUnwrap(storedRecord)
        XCTAssertNil(stored.binding); XCTAssertFalse(stored.dirty)
        let waiting = await library.pending(binding: "pro-1")
        XCTAssertEqual(waiting, [], "nothing waits to go up from an account that cannot write Pro sync")
        binding = nil
        let inVault = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(inVault?.record.text?.title, "Made on the Sync tier", "local, so Vault shows it too")
        binding = "pro-1"; blocked = false
        await library.adoptUnbound(for: try ref())                         // opened under Pro
        let joined = await library.pending(binding: "pro-1")
        XCTAssertEqual(joined.map(\.record.text?.title), ["Made on the Sync tier"])
    }

    func test_EDGE_aTranslationMadeAgainWhileBlocked_showsOverTheOlderBoundCopy_andWinsTheJoin() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Made under Pro", at: "2026-10-16T18:00:00.000Z"))
        await library.markPushed(await library.pending(binding: "pro-1"), dropped: [:])
        blocked = true
        let kept = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(kept?.record.text?.title, "Made under Pro", "a lapsed Pro keeps seeing what it made")
        await library.save(record("Made again", at: "2026-10-16T19:00:00.000Z"))
        let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(shown?.record.text?.title, "Made again", "the newer copy shows, whichever binding holds it")
        XCTAssertNil(shown?.binding)
        blocked = false
        await library.adoptUnbound(for: try ref())
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(pending.map(\.record.text?.title), ["Made again"], "the newer local copy replaces the older bound one and goes up")
        let count = await all().count
        XCTAssertEqual(count, 1)
    }

    // MARK: Remove (tombstone every row)

    func test_remove_tombstonesEveryRowAndBothIdentities() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.applyPulled([record("By guid"), record("By enclosure", guid: nil)], binding: "pro-1")
        await library.remove(try ref(), kind: .translation, lang: "nl")
        let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertNil(shown, "neither row shows")
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(pending.count, 2)
        XCTAssertTrue(pending.allSatisfy { $0.record.deleted == true && $0.record.updatedAt == TranslationClock.stamp(clock) })
        XCTAssertEqual(Set(pending.map(\.record.guid)), ["ep-412", nil], "the guid row and the enclosure row, each by its own identity")
    }

    func test_remove_aBoundRecordWithNoOtherRow_stillTombstonesTheEnclosureIdentity() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Bound"))
        await library.remove(try ref(), kind: .translation, lang: "nl")
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(Set(pending.map(\.record.guid)), ["ep-412", nil], "a row another device wrote and this one has not pulled goes too")
    }

    /// In Vault, and under a profile whose Pro writes are blocked when it holds no row bound to it: local only. A bound
    /// row's removal still waits for Pro, because the server may hold that row.
    func test_remove_aLocalRecord_isDeleted_andSendsNothing_inVaultOrWhileProWritesAreBlocked() async throws {
        for (active, isBlocked) in [(nil, false), ("pro-1", true)] as [(String?, Bool)] {
            try? FileManager.default.removeItem(at: directory)
            let library = makeLibrary()
            binding = active; blocked = isBlocked
            await library.save(record("Local", lang: "de"))
            await library.remove(try ref(), kind: .translation, lang: "de")
            let left = await all()
            XCTAssertEqual(left, [], "\(active ?? "Vault"): no tombstone is bound to the profile")
        }
        try? FileManager.default.removeItem(at: directory)
        let library = makeLibrary()
        binding = "pro-1"; blocked = false
        await library.save(record("Bound", lang: "fr"))
        blocked = true
        await library.remove(try ref(), kind: .translation, lang: "fr")
        let waiting = await library.pending(binding: "pro-1")
        XCTAssertEqual(waiting.count, 2, "a bound row's tombstones wait for Pro")
    }

    // MARK: Push settlement

    func test_markPushed_cleansWhatWentUp_keepsAnEditMadeInFlight_andRemembersEveryDropCode() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        for lang in ["de", "fr", "it", "nl"] { await library.save(record(lang, lang: lang, at: "2026-10-16T18:00:00.000Z")) }
        let pushed = await library.pending(binding: "pro-1").sorted { $0.record.lang < $1.record.lang }   // de fr it nl
        await library.save(record("de edited", lang: "de", at: "2026-10-16T18:00:05.000Z"))               // in flight
        await library.markPushed(pushed, dropped: [1: "too_large", 2: "translation_limit"])
        let de = await library.record(for: try ref(), kind: .translation, lang: "de")
        XCTAssertEqual(de?.dirty, true, "an edit made while the push was in flight goes up next time")
        for (lang, code) in [("fr", "too_large"), ("it", "translation_limit")] {
            let stored = await library.record(for: try ref(), kind: .translation, lang: lang)
            XCTAssertEqual(stored?.dirty, false, lang)
            XCTAssertEqual(stored?.dropCode, code, "\(lang): never re-sent unchanged")
        }
        let nl = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(nl?.dirty, false); XCTAssertNil(nl?.dropCode)
    }

    func test_markPushed_forgetsATombstone_takenOrDropped() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Bound"))
        await library.remove(try ref(), kind: .translation, lang: "nl")
        let waiting = await library.pending(binding: "pro-1")
        XCTAssertEqual(waiting.count, 2, "both tombstones wait to go up")   // control: without it, a stub that stores nothing passes the final check
        await library.markPushed(await library.pending(binding: "pro-1"), dropped: [1: "bad_identity"])
        let left = await all()
        XCTAssertEqual(left, [])
    }

    func test_save_clearsAPreviousDropCode() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("A", at: "2026-10-16T18:00:00.000Z"))
        await library.markPushed(await library.pending(binding: "pro-1"), dropped: [0: "translation_limit"])
        await library.save(record("A again", at: "2026-10-16T18:10:00.000Z"))
        let stored = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(stored?.dirty, true); XCTAssertNil(stored?.dropCode)
    }

    // MARK: Pull

    func test_applyPulled_followsRule4_forLiveRecordsAndTombstones_dirtyOrNot() async throws {
        // (name, local stamp, local dirty, local is a tombstone, pulled stamp, pulled is a tombstone, expected title or nil, expected dirty)
        let cases: [(String, String?, Bool, Bool, String?, Bool, String?, Bool?)] = [
            ("older dirty local → replaced", "2026-10-16T18:00:00.000Z", true, false, "2026-10-16T18:30:00.000Z", false, "Server", false),
            ("newer dirty local → kept", "2026-10-16T19:00:00.000Z", true, false, "2026-10-16T18:30:00.000Z", false, "Local", true),
            ("newer CLEAN local → kept", "2026-10-16T19:00:00.000Z", false, false, "2026-10-16T18:30:00.000Z", false, "Local", false),
            ("a tie → applies", "2026-10-16T18:30:00.000Z", true, false, "2026-10-16T18:30:00.000Z", false, "Server", false),
            ("pulled without updatedAt → applies", "2026-10-16T19:00:00.000Z", false, false, nil, false, "Server", false),
            ("tombstone not older → deletes", "2026-10-16T18:00:00.000Z", false, false, "2026-10-16T18:30:00.000Z", true, nil, nil),
            ("a re-delivered tombstone older than a re-made local → kept", "2026-10-16T19:00:00.000Z", true, false, "2026-10-16T18:30:00.000Z", true, "Local", true),
            ("an older live row under a newer local tombstone → the tombstone stays", "2026-10-16T19:00:00.000Z", true, true, "2026-10-16T18:30:00.000Z", false, nil, nil),
        ]
        for (name, localStamp, localDirty, localIsTombstone, pulledStamp, pulledIsTombstone, title, dirty) in cases {
            try? FileManager.default.removeItem(at: directory)
            let library = makeLibrary()
            binding = "pro-1"
            let local = localIsTombstone ? TranslationRecord.tombstone(of: record("x"), updatedAt: localStamp ?? "") : record("Local", at: localStamp)
            try await TranslationRecordStore(directory: directory).put(StoredTranslation(record: local, binding: "pro-1", dirty: localDirty))
            let server = record("Server", at: pulledStamp)
            await library.applyPulled([pulledIsTombstone ? TranslationRecord.tombstone(of: server, updatedAt: pulledStamp ?? "") : server], binding: "pro-1")
            let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
            XCTAssertEqual(shown?.record.text?.title, title, name)
            if let dirty { XCTAssertEqual(shown?.dirty, dirty, name) }
            if localIsTombstone { let pending = await library.pending(binding: "pro-1"); XCTAssertEqual(pending.count, 1, name) }
        }
    }

    /// A pulled row the library could not write is reported, so the sync step holds the page's cursor and pulls it
    /// again. A refusal because the index is unloaded and a write that threw (here: a read-only directory) both count; a page that
    /// landed whole, and a row rule 4 rightly skipped, do not.
    func test_applyPulled_countsTheRowsItCouldNotWrite_unloadedIndexOrAThrownWrite_notTheOnesItSkippedOrWrote() async throws {
        let older = "2026-10-16T17:00:00.000Z", newer = "2026-10-16T18:30:00.000Z"
        // (name, how the store is broken, pulled is a tombstone, expected count)
        let cases: [(String, String, Bool, Int)] = [
            ("lands whole", "none", false, 0),
            ("unloaded index, live row", "unloaded", false, 1),
            ("unloaded index, tombstone", "unloaded", true, 1),
            ("a write that throws, live row", "readOnly", false, 1),
            ("a delete that throws, tombstone", "readOnly", true, 1),
            ("skipped by rule 4 (the local copy is newer)", "newerLocal", false, 0),
        ]
        for (name, breakage, tombstone, expected) in cases {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
            let store = patientStore()
            let library = makeLibrary(store: store)
            binding = "pro-1"
            var pulled = record("Server", at: newer)
            if tombstone { pulled = .tombstone(of: pulled, updatedAt: newer) }
            switch breakage {
            case "unloaded":
                try makeLockedFile()
            case "readOnly":
                try await store.put(StoredTranslation(record: record("Local", at: older), binding: "pro-1", dirty: false))
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            case "newerLocal":
                try await store.put(StoredTranslation(record: record("Local", at: "2026-10-16T19:00:00.000Z"), binding: "pro-1", dirty: false))
            default: break
            }
            let unwritten = await library.applyPulled([pulled], binding: "pro-1")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            XCTAssertEqual(unwritten, expected, name)
        }
    }

    func test_applyPulled_keepsATranscriptWithoutItsCues() async throws {
        let library = makeLibrary()
        var transcript = TranslationRecord(feedUrl: feed, guid: "ep-412", enclosureUrl: audio, kind: .transcript, lang: "en")
        transcript.cues = [TranslationCue(start: 0, duration: 1, text: "Hi")]; transcript.cueCount = 1
        await library.applyPulled([transcript], binding: "pro-1")
        binding = "pro-1"
        let storedRecord = await library.record(for: try ref(), kind: .transcript, lang: "en")
        let stored = try XCTUnwrap(storedRecord)
        XCTAssertNil(stored.record.cues); XCTAssertEqual(stored.record.cueCount, 1)
    }

    func test_adoptServerCopies_letsTheServerWin_noCopyMeansDeleted_andAnEditSinceIsKept() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Mine", lang: "nl")); await library.save(record("Gone", lang: "de")); await library.save(record("Edited", lang: "fr"))
        let pushed = await library.pending(binding: "pro-1")
        func item(_ lang: String) throws -> StoredTranslation { try XCTUnwrap(pushed.first { $0.record.lang == lang }) }
        await library.markPushed(pushed, dropped: [:])
        await library.save(record("Edited again", lang: "fr", at: "2026-10-16T20:00:00.000Z"))
        // The by-episode read returns both identities' rows; the enclosure-only row comes first and must not be adopted.
        await library.adoptServerCopies([record("Other identity", guid: nil, lang: "nl", at: "2026-10-16T19:30:00.000Z"),
                                         record("Theirs", lang: "nl", at: "2026-10-16T19:00:00.000Z")], replacing: try item("nl"), binding: "pro-1")
        await library.adoptServerCopies([], replacing: try item("de"), binding: "pro-1")
        await library.adoptServerCopies([record("Theirs fr", lang: "fr", at: "2026-10-16T19:00:00.000Z")], replacing: try item("fr"), binding: "pro-1")
        let nl = await library.record(for: try ref(), kind: .translation, lang: "nl")
        let de = await library.record(for: try ref(), kind: .translation, lang: "de")
        let fr = await library.record(for: try ref(), kind: .translation, lang: "fr")
        XCTAssertEqual(nl?.record.text?.title, "Theirs"); XCTAssertEqual(nl?.dirty, false)
        XCTAssertNil(de)
        XCTAssertEqual(fr?.record.text?.title, "Edited again", "an edit made since the push is left alone")
    }

    // MARK: A removed profile (never-pushed translations are never deleted by a profile change)

    func test_releaseAll_keepsWhatTheServerNeverTook_asLocal_andForgetsWhatItHolds() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Pushed", lang: "nl")); await library.save(record("Dropped", lang: "fr"))
        let first = await library.pending(binding: "pro-1").sorted { $0.record.lang < $1.record.lang }   // fr nl
        await library.markPushed(first, dropped: [0: "translation_limit"])
        await library.save(record("Never pushed", lang: "de"))
        await library.save(record("Removed", lang: "it")); await library.remove(try ref(), kind: .translation, lang: "it")
        binding = "pro-2"; await library.save(record("Another profile's", lang: "es"))
        await library.releaseAll(boundTo: "pro-1")
        binding = nil                                                      // Vault
        for (lang, title) in [("de", "Never pushed"), ("fr", "Dropped")] {
            let kept = await library.record(for: try ref(), kind: .translation, lang: lang)
            XCTAssertEqual(kept?.record.text?.title, title, "\(lang): the server never took it, so it stays as a local record")
            XCTAssertNil(kept?.binding, lang); XCTAssertEqual(kept?.dirty, false, lang); XCTAssertNil(kept?.dropCode, lang)
        }
        let pushed = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertNil(pushed, "the server holds it")
        let left = await Set(all().map { "\($0.binding ?? "local") \($0.record.lang)" })
        XCTAssertEqual(left, ["local de", "local fr", "pro-2 es"], "no tombstone survives; another profile's records are untouched")
    }

    func test_EDGE_releaseAll_keepsTheNewerCopy_whereALocalRecordAlreadySits() async throws {
        let library = makeLibrary()
        await library.save(record("Older local", lang: "de", at: "2026-10-16T17:00:00.000Z"))
        await library.save(record("Newer local", lang: "fr", at: "2026-10-16T20:00:00.000Z"))
        binding = "pro-1"
        await library.save(record("Newer, never pushed", lang: "de", at: "2026-10-16T18:00:00.000Z"))
        await library.save(record("Older, never pushed", lang: "fr", at: "2026-10-16T18:00:00.000Z"))
        await library.releaseAll(boundTo: "pro-1")
        binding = nil
        let de = await library.record(for: try ref(), kind: .translation, lang: "de")
        let fr = await library.record(for: try ref(), kind: .translation, lang: "fr")
        XCTAssertEqual(de?.record.text?.title, "Newer, never pushed"); XCTAssertEqual(fr?.record.text?.title, "Newer local")
        let count = await all().count
        XCTAssertEqual(count, 2, "one local record per key, and nothing left bound")
    }

    /// Account deletion: the server holds nothing any more, so a record it took is kept too; a tombstone still goes.
    func test_releaseAll_keepingPushed_keepsEveryLiveRecordAsLocal_butStillForgetsTombstones() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Pushed", lang: "nl"))
        await library.markPushed(await library.pending(binding: "pro-1"), dropped: [:])
        await library.save(record("Removed", lang: "it")); await library.remove(try ref(), kind: .translation, lang: "it")
        await library.releaseAll(boundTo: "pro-1", keepingPushed: true)
        binding = nil
        let pushed = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(pushed?.record.text?.title, "Pushed"); XCTAssertNil(pushed?.binding); XCTAssertEqual(pushed?.dirty, false)
        let left = await Set(all().map { "\($0.binding ?? "local") \($0.record.lang)" })
        XCTAssertEqual(left, ["local nl"], "the tombstones are gone; nothing is left bound")
    }

    /// A pulled transcript is kept without its cues, so as a local record it has no text, and under the next
    /// Pro account it would go up as `kind: transcript` with a cue count and no cues, which the server drops as `bad_cues`. Only
    /// that record is forgotten; a translation, and a transcript this device made (it has its cues), stay.
    func test_releaseAll_keepingPushed_forgetsAPulledTranscriptThatCarriesNoCues_butKeepsTheRest() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        var pulled = TranslationRecord(feedUrl: feed, guid: "ep-412", enclosureUrl: audio, kind: .transcript, lang: "en", updatedAt: "2026-10-16T18:00:00.000Z")
        pulled.cues = [TranslationCue(start: 0, duration: 1, text: "Hi")]; pulled.cueCount = 1
        await library.applyPulled([pulled], binding: "pro-1")                  // stored without cues
        var made = TranslationRecord(feedUrl: feed, guid: "ep-412", enclosureUrl: audio, kind: .transcript, lang: "de", updatedAt: "2026-10-16T18:00:00.000Z")
        made.cues = [TranslationCue(start: 0, duration: 1, text: "Hallo")]; made.cueCount = 1
        await library.save(made)                                               // this device's own, with cues, waiting to go up
        await library.save(record("Pushed", lang: "nl"))
        await library.markPushed(await library.pending(binding: "pro-1").filter { $0.record.kind == .translation }, dropped: [:])
        await library.releaseAll(boundTo: "pro-1", keepingPushed: true)
        let left = await Set(all().map { "\($0.binding ?? "local") \($0.record.kind.rawValue) \($0.record.lang)" })
        XCTAssertEqual(left, ["local translation nl", "local transcript de"], "the cue-less pulled transcript is forgotten; nothing is left bound")
        binding = "pro-2"
        await library.adoptUnbound(for: try ref())
        let pushable = await library.pending(binding: "pro-2")
        XCTAssertTrue(pushable.allSatisfy { $0.record.kind != .transcript || $0.record.cues != nil }, "nothing cue-less goes up under the next account")
    }

    // MARK: Other episodes, kinds and languages are left alone

    func test_adoptUnbound_andRemove_leaveOtherEpisodesAndLanguagesAlone() async throws {
        let library = makeLibrary()
        let other = try ref(guid: "ep-999", audio: "https://cdn.example.com/999.mp3")
        var elsewhere = record("Other episode"); elsewhere.guid = "ep-999"; elsewhere.enclosureUrl = "https://cdn.example.com/999.mp3"
        await library.save(elsewhere)
        await library.save(record("Same episode, German", lang: "de"))
        binding = "pro-1"
        await library.adoptUnbound(for: try ref())
        let strayStored = await library.record(for: other, kind: .translation, lang: "nl")
        let stray = try XCTUnwrap(strayStored)
        XCTAssertNil(stray.binding, "another episode's local record does not join the profile"); XCTAssertFalse(stray.dirty)
        await library.save(record("Same episode, Dutch"))
        await library.remove(try ref(), kind: .translation, lang: "nl")
        let german = await library.record(for: try ref(), kind: .translation, lang: "de")
        XCTAssertEqual(german?.record.text?.title, "Same episode, German", "removing Dutch leaves German")
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(Set(pending.map(\.record.lang)), ["de", "nl"], "German joined; only Dutch was tombstoned")
        XCTAssertEqual(pending.filter { $0.record.deleted == true }.map(\.record.lang), ["nl", "nl"])
        let otherEpisode = await library.record(for: other, kind: .translation, lang: "nl")
        XCTAssertEqual(otherEpisode?.record.text?.title, "Other episode")
    }

    func test_pending_isOnlyThatProfilesDirtyRecords() async throws {
        let library = makeLibrary()
        binding = "pro-1"; await library.save(record("Mine", lang: "nl"))
        binding = "pro-2"; await library.save(record("Theirs", lang: "de"))
        binding = nil; await library.save(record("Local", lang: "fr"))
        let pending = await library.pending(binding: "pro-1")
        XCTAssertEqual(pending.map(\.record.text?.title), ["Mine"])
    }

    // MARK: The app's wiring: `init(store:settings:)`

    func test_settingsWiring_bindsToAYourPodsProfileOnly_followsTheProWriteGate_andReadsAGoneManagerAsNone() async throws {
        let suite = "TranslationLibraryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings: SettingsManager? = SettingsManager(defaults: defaults)
        let pro = ServerProfile(name: "YourPods", baseUrl: "https://example.com", profileType: .yourpodsPro)
        let nextcloud = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example.com")
        defaults.set(try JSONEncoder().encode([pro, nextcloud]), forKey: "serverProfiles")
        let library = TranslationLibrary(store: TranslationRecordStore(directory: directory), settings: try XCTUnwrap(settings))
        func savedBinding(_ lang: String) async throws -> String? {
            await library.save(record(lang, lang: lang))
            let stored = await library.record(for: try ref(), kind: .translation, lang: lang)
            return try XCTUnwrap(stored).binding
        }
        settings?.activeProfileId = pro.id
        settings?.recordProVerdict(isPro: true)
        let underPro = try await savedBinding("nl")
        XCTAssertEqual(underPro, pro.id)
        settings?.activeProfileId = nextcloud.id
        let underNextcloud = try await savedBinding("de")
        XCTAssertNil(underNextcloud, "only a YourPods profile binds")
        settings?.activeProfileId = pro.id
        settings?.recordProVerdict(isPro: false)                           // the free Sync tier: Pro sync writes are blocked
        let blockedBinding = try await savedBinding("fr")
        XCTAssertNil(blockedBinding, "the Sync tier's translations stay local")
        settings?.recordProVerdict(isPro: true)                            // Pro again: the account binds, so the leg below can tell a gone manager from it
        let boundAgain = try await savedBinding("es")
        XCTAssertEqual(boundAgain, pro.id, "control: until the manager goes, this account binds")
        settings = nil
        let gone = try await savedBinding("it")
        XCTAssertNil(gone, "a gone manager reads as no profile: the library holds it weakly")
    }

    // MARK: Compare-and-set: a settlement never overwrites a newer record

    /// Runs `inject` once, at the library's next point between a read of the store and the write that depends on it.
    private func landOnce(in library: TranslationLibrary, _ inject: @escaping () async -> Void) {
        library.readWriteGapHook = { [weak library] in
            library?.readWriteGapHook = nil
            await inject()
        }
    }

    func test_store_putIfUnchanged_writesOnlyWhenTheStoredValueIsTheOneRead() async throws {
        let store = TranslationRecordStore(directory: directory)       // the directory does not exist yet: it reads as empty
        let v1 = StoredTranslation(record: record("v1"), binding: "pro-1", dirty: true)
        let v2 = StoredTranslation(record: record("v2", at: "2026-10-16T19:00:00.000Z"), binding: "pro-1", dirty: true)
        let v3 = StoredTranslation(record: record("v3", at: "2026-10-16T20:00:00.000Z"), binding: "pro-1", dirty: false)
        let key = try XCTUnwrap(v1.key)
        let steps: [(name: String, new: StoredTranslation, old: StoredTranslation?, writes: Bool, holds: StoredTranslation)] = [
            ("absent, expected absent", v1, nil, true, v1),
            ("present, expected absent", v2, nil, false, v1),
            ("present, expected what is there", v2, v1, true, v2),
            ("present, expected a stale copy", v3, v1, false, v2),
        ]
        for step in steps {
            let wrote = try await store.put(step.new, ifUnchangedFrom: step.old)
            XCTAssertEqual(wrote, step.writes, step.name)
            let held = await store.get(key)
            XCTAssertEqual(held, step.holds, "\(step.name): the index")
            let onDisk = await TranslationRecordStore(directory: directory).get(key)
            XCTAssertEqual(onDisk, step.holds, "\(step.name): the file")
        }
        let removedV2 = try await store.remove(key, ifUnchangedFrom: v2)
        XCTAssertTrue(removedV2, "control: the record is removable once expectation and store agree")
        let wroteOverAbsent = try await store.put(v3, ifUnchangedFrom: v2)
        XCTAssertFalse(wroteOverAbsent, "absent, expected a copy")
        let stillAbsent = await TranslationRecordStore(directory: directory).get(key)
        XCTAssertNil(stillAbsent)
    }

    func test_store_removeIfUnchanged_removesOnlyWhenTheStoredValueIsTheOneRead() async throws {
        let store = TranslationRecordStore(directory: directory)
        let v1 = StoredTranslation(record: record("v1"), binding: "pro-1", dirty: true)
        let v2 = StoredTranslation(record: record("v2", at: "2026-10-16T19:00:00.000Z"), binding: "pro-1", dirty: true)
        let key = try XCTUnwrap(v1.key)
        let file = directory.appendingPathComponent(key.fileName)
        try await store.put(v1)
        let staleCopy = try await store.remove(key, ifUnchangedFrom: v2)
        XCTAssertFalse(staleCopy, "a stale expectation removes nothing")
        let expectedAbsent = try await store.remove(key, ifUnchangedFrom: nil)
        XCTAssertFalse(expectedAbsent, "a record that is there is not absent")
        let held = await store.get(key)
        XCTAssertEqual(held, v1, "the index is unchanged")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the file is unchanged")
        let removed = try await store.remove(key, ifUnchangedFrom: v1)
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let nothingThere = try await store.remove(key, ifUnchangedFrom: nil)
        XCTAssertTrue(nothingThere, "absent and expected absent: nothing to remove, nothing changed")
    }

    func test_markPushed_doesNotOverwriteASaveOrARemoveMadeBetweenItsReadAndItsWrite() async throws {
        for removeInstead in [false, true] {
            try? FileManager.default.removeItem(at: directory)
            let library = makeLibrary()
            binding = "pro-1"
            await library.save(record("v1", at: "2026-10-16T18:00:00.000Z"))
            let pushed = await library.pending(binding: "pro-1")
            let episode = try ref()
            landOnce(in: library) { [self] in
                if removeInstead { await library.remove(episode, kind: .translation, lang: "nl") }
                else { await library.save(record("v2", at: "2026-10-16T19:00:00.000Z")) }
            }
            await library.markPushed(pushed, dropped: [:])
            let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
            if removeInstead {
                XCTAssertNil(shown, "the Remove stands")
                let tombstones = await library.pending(binding: "pro-1")
                XCTAssertEqual(tombstones.count, 2, "and its tombstones still go up")
            } else {
                XCTAssertEqual(shown?.record.text?.title, "v2", "the newer save stands")
                XCTAssertEqual(shown?.dirty, true, "and still goes up")
            }
        }
    }

    func test_markPushed_doesNotForgetATranslationMadeAgainBetweenReadingItsTombstoneAndForgettingIt() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("v1", at: "2026-10-16T18:00:00.000Z"))
        await library.markPushed(await library.pending(binding: "pro-1"), dropped: [:])
        await library.remove(try ref(), kind: .translation, lang: "nl")
        let tombstones = await library.pending(binding: "pro-1")
        let guidTombstone = try XCTUnwrap(tombstones.first { $0.record.guid != nil })
        landOnce(in: library) { [self] in await library.save(record("Translated again", at: "2026-10-16T19:00:00.000Z")) }
        await library.markPushed([guidTombstone], dropped: [:])
        let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(shown?.record.text?.title, "Translated again", "the tombstone went up, but the new translation is not forgotten with it")
        XCTAssertEqual(shown?.dirty, true)
    }

    func test_applyPulled_doesNotOverwriteASaveMadeBetweenItsReadAndItsWrite_liveOrTombstone() async throws {
        for pulledIsTombstone in [false, true] {
            try? FileManager.default.removeItem(at: directory)
            let library = makeLibrary()
            binding = "pro-1"
            await library.save(record("v1", at: "2026-10-16T18:00:00.000Z"))
            let server = record("Server", at: "2026-10-16T18:30:00.000Z")           // newer than v1, so it applies to what it read
            landOnce(in: library) { [self] in await library.save(record("v3", at: "2026-10-16T19:00:00.000Z")) }
            await library.applyPulled([pulledIsTombstone ? .tombstone(of: server, updatedAt: "2026-10-16T18:30:00.000Z") : server], binding: "pro-1")
            let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
            XCTAssertEqual(shown?.record.text?.title, "v3", pulledIsTombstone ? "tombstone" : "live")
            XCTAssertEqual(shown?.dirty, true)
        }
    }

    func test_adoptServerCopies_doesNotOverwriteASaveMadeBetweenItsReadAndItsWrite_copyOrNone() async throws {
        for serverHasACopy in [true, false] {
            try? FileManager.default.removeItem(at: directory)
            let library = makeLibrary()
            binding = "pro-1"
            await library.save(record("Mine"))
            let pushed = await library.pending(binding: "pro-1")
            await library.markPushed(pushed, dropped: [:])
            landOnce(in: library) { [self] in await library.save(record("Edited again", at: "2026-10-16T20:00:00.000Z")) }
            let items = serverHasACopy ? [record("Theirs", at: "2026-10-16T19:00:00.000Z")] : []
            await library.adoptServerCopies(items, replacing: try XCTUnwrap(pushed.first), binding: "pro-1")
            let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
            XCTAssertEqual(shown?.record.text?.title, "Edited again", serverHasACopy ? "a server copy" : "a newer delete")
            XCTAssertEqual(shown?.dirty, true)
        }
    }

    func test_adoptUnbound_doesNotOverwriteABoundRecordWrittenBetweenItsReadAndItsWrite() async throws {
        let store = TranslationRecordStore(directory: directory)
        let library = makeLibrary(store: store)
        await library.save(record("Local"))
        binding = "pro-1"
        landOnce(in: library) { [self] in
            try? await store.put(StoredTranslation(record: record("Newer bound", at: "2026-10-16T19:00:00.000Z"), binding: "pro-1", dirty: true))
        }
        await library.adoptUnbound(for: try ref())
        let shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(shown?.record.text?.title, "Newer bound")
        let everything = await all()
        XCTAssertEqual(everything.count, 1, "the local file went either way")
    }

    func test_adoptUnbound_keepsALocalRecordSavedAfterItWasRead_andReleaseAllKeepsABoundOneSavedAfterIt() async throws {
        let store = TranslationRecordStore(directory: directory)
        let library = makeLibrary(store: store)
        await library.save(record("Local"))
        binding = "pro-1"
        landOnce(in: library) { [self] in
            try? await store.put(StoredTranslation(record: record("Newer local", at: "2026-10-16T19:00:00.000Z"), binding: nil, dirty: false))
        }
        await library.adoptUnbound(for: try ref())
        var shown = await library.record(for: try ref(), kind: .translation, lang: "nl")
        XCTAssertEqual(shown?.record.text?.title, "Newer local", "the local file was not removed over a newer save")
        XCTAssertNil(shown?.binding)
        // The same for a profile going away: a server-held record that was saved again after releaseAll read it stays.
        try? FileManager.default.removeItem(at: directory)
        let second = TranslationRecordStore(directory: directory)
        let releasing = makeLibrary(store: second)
        await releasing.save(record("Held by the server", lang: "de"))
        await releasing.markPushed(await releasing.pending(binding: "pro-1"), dropped: [:])
        landOnce(in: releasing) { [self] in
            try? await second.put(StoredTranslation(record: record("Saved again", lang: "de", at: "2026-10-16T19:00:00.000Z"), binding: "pro-1", dirty: true))
        }
        await releasing.releaseAll(boundTo: "pro-1")
        shown = await releasing.record(for: try ref(), kind: .translation, lang: "de")
        XCTAssertEqual(shown?.record.text?.title, "Saved again", "the bound file was not removed over a newer save")
    }

    // MARK: A failed listing is not cached

    func test_store_aFailedFirstListing_isRetriedOnTheNextCall_andRefusesToCompareMeanwhile() async throws {
        try Data("not a directory".utf8).write(to: directory)               // a file where the directory belongs: the listing fails, and not with "no such file"
        let store = TranslationRecordStore(directory: directory)
        let stored = StoredTranslation(record: record("On disk"), binding: "pro-1", dirty: true)
        let during = await store.all()
        XCTAssertEqual(during, [])
        var refused = true
        do { refused = try await store.put(stored, ifUnchangedFrom: nil) } catch { XCTFail("it must refuse, not try to write: \(error)") }
        XCTAssertFalse(refused, "absent is unknown while the listing fails, so nothing is compared or written")
        try FileManager.default.removeItem(at: directory)
        try await TranslationRecordStore(directory: directory).put(stored)
        let after = await store.all()
        XCTAssertEqual(after, [stored], "the next call lists again instead of keeping the empty index")
    }

    /// A read error that is not the data-protection kind is permanent, like a decode failure: the file is skipped
    /// and the index loads. A directory named `*.json` stands in for it (reading it throws `EISDIR`, Cocoa `fileReadUnknown`).
    func test_store_aFileThatCannotBeReadForAnotherReason_isSkippedForGood_andTheIndexLoads() async throws {
        let stored = StoredTranslation(record: record("On disk"), binding: "pro-1", dirty: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("broken.json"), withIntermediateDirectories: true)
        let store = TranslationRecordStore(directory: directory)
        var wrote = false
        do { wrote = try await store.put(stored, ifUnchangedFrom: nil) } catch { XCTFail("\(error)") }
        XCTAssertTrue(wrote, "a read error that is not a protection error is not retried")
    }

    /// m1 (ii): a protection-kind read error (here EACCES) keeps the index unloaded, so nothing is compared meanwhile, and a
    /// later call reads again. It re-reads only the file that failed: the one that read is not read again, as a change
    /// made to its file meanwhile does not show. With the default spacing the next call does not read at all.
    func test_store_aFileThatCannotBeReadForProtection_isRetried_andOnlyThatFile() async throws {
        let first = StoredTranslation(record: record("First", lang: "nl"), binding: "pro-1", dirty: true)
        let second = StoredTranslation(record: record("Second", lang: "de"), binding: "pro-1", dirty: true)
        try await TranslationRecordStore(directory: directory).put(first)
        let locked = try makeLockedFile()
        let store = TranslationRecordStore(directory: directory, retryInterval: 0, maxReadAttempts: 1_000)
        var refused = true
        do { refused = try await store.put(second, ifUnchangedFrom: nil) } catch { XCTFail("it must refuse, not write: \(error)") }
        XCTAssertFalse(refused, "a file it could not read may hold this very record, so absent is unknown")
        var edited = first; edited.record.text = TranslationText(title: "Edited on disk")
        try JSONEncoder().encode(edited).write(to: directory.appendingPathComponent(try XCTUnwrap(first.key).fileName))   // not read again
        try unlock(locked)
        try Data("not json".utf8).write(to: locked)                                                                  // reads now, never decodes
        let after = await store.all()
        XCTAssertEqual(after, [first], "the failed file was read again and is skipped for good; the first stayed in the index")
        var wrote = false
        do { wrote = try await store.put(second, ifUnchangedFrom: nil) } catch { XCTFail("\(error)") }
        XCTAssertTrue(wrote, "and the index is loaded")

        // The default spacing: a call right after a failed read does not read again.
        try? FileManager.default.removeItem(at: directory)
        let sealed = try makeLockedFile()
        let spaced = TranslationRecordStore(directory: directory)
        _ = await spaced.all()
        try unlock(sealed)
        var spacedWrite = true
        do { spacedWrite = try await spaced.put(second, ifUnchangedFrom: nil) } catch { XCTFail("\(error)") }
        XCTAssertFalse(spacedWrite, "the retry is spaced out: this call is too soon after the failed read")
    }

    /// m1: a protection error that never clears is given up on after `maxReadAttempts` reads, so the index loads without it.
    func test_store_aFileThatNeverBecomesReadable_isGivenUpOn_afterTheLastAttempt() async throws {
        let stored = StoredTranslation(record: record("On disk"), binding: "pro-1", dirty: true)
        try makeLockedFile()
        let store = TranslationRecordStore(directory: directory, retryInterval: 0, maxReadAttempts: 3)
        _ = await store.all()                                                    // read 1 fails
        var second = true, third = false
        do { second = try await store.put(stored, ifUnchangedFrom: nil) } catch { XCTFail("\(error)") }   // read 2 fails
        XCTAssertFalse(second, "still within the attempts: unloaded")
        do { third = try await store.put(stored, ifUnchangedFrom: nil) } catch { XCTFail("\(error)") }    // read 3 fails: given up
        XCTAssertTrue(third, "after the last attempt the file is skipped for good and the index is loaded")
    }

    /// m1 (iii): a release that wrote nothing is not a release. While the index is unloaded every compare-and-set write is
    /// refused, and `releaseAll` says so (a failure count) instead of logging "released N".
    func test_releaseAll_whileTheStoreIsUnloaded_countsTheWritesItCouldNotMake() async throws {
        try makeLockedFile()
        let library = makeLibrary(store: patientStore())
        binding = "pro-1"
        await library.save(record("Never pushed", lang: "de"))                  // bound and dirty: it would be kept as a local record
        await library.save(record("Also never pushed", lang: "fr"))
        let failed = await library.releaseAll(boundTo: "pro-1")
        XCTAssertEqual(failed, 2, "neither record could be moved to a local one")
        binding = nil
        let stillBound = await all().filter { $0.binding == "pro-1" }
        XCTAssertEqual(stillBound.count, 2, "and nothing was lost: they are still on disk for the next release")
        // Control: with a loaded store the same release reports no failure.
        try? FileManager.default.removeItem(at: directory)
        let working = makeLibrary()
        binding = "pro-1"
        await working.save(record("Never pushed", lang: "de"))
        let none = await working.releaseAll(boundTo: "pro-1")
        XCTAssertEqual(none, 0)
    }

    // MARK: Store

    func test_store_readsBackWhatItWrote_inANewInstance_andSkipsAnUnreadableFile() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Persisted"))
        try Data("not json".utf8).write(to: directory.appendingPathComponent("junk.json"))
        let titles = await all().map(\.record.text?.title)
        XCTAssertEqual(titles, ["Persisted"])
    }

    func test_store_skipsAFileFiledUnderTheWrongName_andOneWithAnUnknownSchemaVersion() async throws {
        let library = makeLibrary()
        binding = "pro-1"
        await library.save(record("Persisted"))
        let misfiled = StoredTranslation(record: record("Misfiled", lang: "es"), binding: "pro-1", dirty: true)
        try JSONEncoder().encode(misfiled).write(to: directory.appendingPathComponent("copy.json"))   // valid, but not under its own key's name
        var future = StoredTranslation(record: record("From a newer app", lang: "de"), binding: "pro-1", dirty: true)
        future.schemaVersion = 2
        let futureKey = try XCTUnwrap(future.key)
        try JSONEncoder().encode(future).write(to: directory.appendingPathComponent(futureKey.fileName))
        let titles = await all().map(\.record.text?.title)
        XCTAssertEqual(titles, ["Persisted"])
    }

    func test_defaultDirectory_isYourPodsTranslationsInApplicationSupport() {
        let url = TranslationRecordStore.defaultDirectory()
        XCTAssertEqual(url.map { Array($0.pathComponents.suffix(2)) }, ["YourPods", "Translations"])
        XCTAssertTrue(url?.path.contains("Application Support") == true)
    }
}
