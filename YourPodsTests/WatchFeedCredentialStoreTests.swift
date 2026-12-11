// YourPodsTests/WatchFeedCredentialStoreTests.swift
import XCTest
@testable import YourPods

/// The Watch's store for the feed logins the iPhone copies to it. The decision logic (`accepts`, `diff`) and
/// `replaceAll` run over an in-memory Keychain; one test runs the real Keychain, under a test service of its own.
final class WatchFeedCredentialStoreTests: XCTestCase {

    // Distinctive on purpose: a substring scan for a value like "p" proves nothing.
    private let secret = "hunter2-SECRET"
    private let userName = "alice-USER"

    private let suiteName = "WatchFeedCredentialStoreTests-\(UUID())"
    private let testService = "com.yourpods.tests.watchfeed.\(UUID())"
    private var defaults: UserDefaults!
    private var keychain: FakeWatchFeedCredentialKeychain!
    private var store: WatchFeedCredentialStore!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        keychain = FakeWatchFeedCredentialKeychain()
        store = WatchFeedCredentialStore(keychain: keychain, defaults: defaults)
    }

    override func tearDown() {
        // Items a failed assertion left behind in the real Keychain must not outlive the test.
        let system = SystemWatchFeedCredentialKeychain(service: testService)
        for account in system.accounts() { system.delete(account: account) }
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = nil
        keychain = nil
        store = nil
        super.tearDown()
    }

    private func credential(_ feed: String, password: String? = nil) -> WatchWireFormat.FeedCredential {
        WatchWireFormat.FeedCredential(feedUrl: "https://\(feed).example.com/feed.xml",
                                       username: userName, password: password ?? secret)
    }

    private func credentialSet(_ version: Int64, _ credentials: WatchWireFormat.FeedCredential...) -> WatchWireFormat.FeedCredentialSet {
        .init(version: version, items: credentials)
    }

    // MARK: - accepts

    func test_accepts_onlyStrictlyNewerVersions_table() {
        let rows: [(version: Int64, lastApplied: Int64?, expected: Bool)] = [
            (5, nil, true),
            (6, 5, true),
            (5, 5, false),
            (4, 5, false),
        ]
        for row in rows {
            XCTAssertEqual(WatchFeedCredentialStore.accepts(version: row.version, lastApplied: row.lastApplied),
                           row.expected,
                           "version \(row.version) against \(String(describing: row.lastApplied))")
        }
    }

    // MARK: - diff

    func test_diff_upsertsEveryIncoming_andDeletesTheRest() {
        let a = credential("a"), b = credential("b"), c = credential("c")
        let bChanged = credential("b", password: "new-" + secret)

        let rows: [(name: String, stored: Set<String>, incoming: [WatchWireFormat.FeedCredential],
                    upserts: [WatchWireFormat.FeedCredential], deletes: Set<String>)] = [
            ("overlap: every incoming is upserted (its value may have changed), the rest is deleted",
             [a.feedUrl, b.feedUrl], [bChanged, c], [bChanged, c], [a.feedUrl]),
            ("nothing stored: nothing to delete", [], [a, b], [a, b], []),
            ("EDGE: an empty set deletes everything stored", [a.feedUrl, b.feedUrl], [], [], [a.feedUrl, b.feedUrl]),
            ("EDGE: identical sets still upsert and delete nothing", [a.feedUrl], [a], [a], []),
        ]
        for row in rows {
            let result = WatchFeedCredentialStore.diff(stored: row.stored, incoming: row.incoming)
            XCTAssertEqual(result.upserts, row.upserts, row.name)
            XCTAssertEqual(result.deletes, row.deletes, row.name)
        }
    }

    // MARK: - replaceAll

    func test_replaceAll_replacesTheSet_andAnEmptySetWipesIt() {
        let a = credential("a"), b = credential("b"), c = credential("c")
        let bChanged = credential("b", password: "new-" + secret)

        XCTAssertTrue(store.replaceAll(with: credentialSet(1, a, b)))
        XCTAssertEqual(store.credential(forFeedUrl: a.feedUrl), a)
        XCTAssertEqual(store.credential(forFeedUrl: b.feedUrl), b)
        XCTAssertNil(store.credential(forFeedUrl: "https://unknown.example.com/feed.xml"))

        XCTAssertTrue(store.replaceAll(with: credentialSet(2, bChanged, c)))
        XCTAssertNil(store.credential(forFeedUrl: a.feedUrl), "a feed missing from the new set is deleted")
        XCTAssertEqual(store.credential(forFeedUrl: b.feedUrl), bChanged, "a feed in both is updated")
        XCTAssertEqual(store.credential(forFeedUrl: c.feedUrl), c)
        XCTAssertEqual(Set(keychain.accounts()), [b.feedUrl, c.feedUrl])

        XCTAssertTrue(store.replaceAll(with: credentialSet(3)), "an empty set is a real answer, and it is applied")
        XCTAssertEqual(keychain.accounts(), [], "an empty set wipes every stored login")
        XCTAssertNil(store.credential(forFeedUrl: b.feedUrl))
        XCTAssertNil(store.credential(forFeedUrl: c.feedUrl))
    }

    func test_replaceAll_ignoresAnOlderSet() {
        let a = credential("a"), b = credential("b")
        XCTAssertTrue(store.replaceAll(with: credentialSet(2, a)))
        let callsAfterV2 = keychain.callLog

        XCTAssertFalse(store.replaceAll(with: credentialSet(1, b)), "an older set is refused")
        XCTAssertFalse(store.replaceAll(with: credentialSet(2, b)), "the same version is not newer")
        XCTAssertFalse(store.replaceAll(with: credentialSet(0)), "a stale empty set must not wipe the newer one")

        XCTAssertEqual(store.credential(forFeedUrl: a.feedUrl), a, "version 2's items remain")
        XCTAssertNil(store.credential(forFeedUrl: b.feedUrl))
        XCTAssertEqual(keychain.callLog, callsAfterV2, "a refused set makes no Keychain write at all")

        XCTAssertTrue(store.replaceAll(with: credentialSet(3, b)), "a newer set is still applied after a refusal")
        XCTAssertNil(store.credential(forFeedUrl: a.feedUrl))
        XCTAssertEqual(store.credential(forFeedUrl: b.feedUrl), b)
    }

    func test_versionIsTheOnlyThingInDefaults() {
        let version: Int64 = 1_763_000_000_000 // a millisecond clock: past Int32.max
        XCTAssertTrue(store.replaceAll(with: credentialSet(version, credential("a"), credential("b"))))

        let domain = defaults.persistentDomain(forName: suiteName) ?? [:]
        XCTAssertEqual(Set(domain.keys), [WatchFeedCredentialStore.versionDefaultsKey],
                       "the version is the only thing this store writes to defaults")
        XCTAssertEqual((domain[WatchFeedCredentialStore.versionDefaultsKey] as? NSNumber)?.int64Value, version,
                       "the version is stored whole, not truncated to 32 bits")

        // Nothing in the suite, and nothing it inherits, may carry a credential.
        for (key, value) in defaults.dictionaryRepresentation() {
            let text = "\(key)=\(value)"
            XCTAssertFalse(text.contains(secret), "defaults key \(key) holds the password")
            XCTAssertFalse(text.contains(userName), "defaults key \(key) holds the username")
        }
    }

    // MARK: - The real Keychain

    func test_systemKeychain_roundTrip_underATestService() {
        let system = SystemWatchFeedCredentialKeychain(service: testService)
        let first = credential("a"), second = credential("b")
        XCTAssertEqual(system.accounts(), [], "a fresh test service holds nothing")

        XCTAssertTrue(system.upsert(first))
        XCTAssertEqual(system.read(account: first.feedUrl), first, "the login round-trips, password and all")
        XCTAssertEqual(system.accounts(), [first.feedUrl])

        let updated = credential("a", password: "new-" + secret)
        XCTAssertTrue(system.upsert(updated), "upserting an existing account updates it")
        XCTAssertEqual(system.read(account: first.feedUrl), updated)

        XCTAssertTrue(system.upsert(second))
        XCTAssertEqual(Set(system.accounts()), [first.feedUrl, second.feedUrl])

        system.delete(account: first.feedUrl)
        XCTAssertNil(system.read(account: first.feedUrl))
        XCTAssertEqual(system.accounts(), [second.feedUrl])

        let otherService = SystemWatchFeedCredentialKeychain(service: testService + ".other")
        XCTAssertEqual(otherService.accounts(), [], "a service sees only its own items")
        XCTAssertNil(otherService.read(account: second.feedUrl))
    }
}

/// An in-memory `WatchFeedCredentialKeychain` that records its writes.
// Concurrency-safety: every access to `items` and `log` goes through `lock`.
final class FakeWatchFeedCredentialKeychain: WatchFeedCredentialKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: WatchWireFormat.FeedCredential] = [:]
    private var log: [String] = []

    /// `upsert <account>` and `delete <account>` entries, in call order.
    var callLog: [String] { lock.lock(); defer { lock.unlock() }; return log }

    func accounts() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return items.keys.sorted()
    }

    func read(account: String) -> WatchWireFormat.FeedCredential? {
        lock.lock(); defer { lock.unlock() }
        return items[account]
    }

    @discardableResult
    func upsert(_ credential: WatchWireFormat.FeedCredential) -> Bool {
        lock.lock(); defer { lock.unlock() }
        log.append("upsert \(credential.feedUrl)")
        items[credential.feedUrl] = credential
        return true
    }

    func delete(account: String) {
        lock.lock(); defer { lock.unlock() }
        log.append("delete \(account)")
        items[account] = nil
    }
}
