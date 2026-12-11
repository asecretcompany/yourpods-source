import XCTest
@testable import YourPods

final class ServerProfileDecodingTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ServerProfileDecodingTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Per-entry decode

    /// STORE-12 / MODEL-5: one profile a newer build saved used to fail the whole `[ServerProfile]` decode, so every reader saw no
    /// profiles and the next save wrote a single new profile over all of them. Unreadable entries are skipped, never coerced.
    func test_aProfileThisBuildCannotRead_doesNotHideItsSiblings() {
        let json = #"""
        [{"id":"a","name":"Home","baseUrl":"https://nc.example","username":"u","deviceId":"d","profileType":"gpodder"},
         {"id":"b","name":"Future","baseUrl":"https://f.example","profileType":"futureType"},
         {"id":"c","name":"Cloud","baseUrl":"https://c.example","profileType":"gpodder","storedAuthMethod":"futureAuth"}]
        """#
        defaults.set(Data(json.utf8), forKey: "serverProfiles")
        XCTAssertEqual(ServerProfile.loadSaved(from: defaults).map(\.id), ["a"])
        let settings = SettingsManager(defaults: defaults)
        settings.activeProfileId = "a"
        XCTAssertEqual(settings.activeProfile?.id, "a")
    }

    // MARK: - Stored format

    /// The stored format is unchanged: what this build reads and writes back decodes with the all-or-nothing
    /// `[ServerProfile]` decode every older build uses, to the same profiles, and carries the same JSON.
    /// (`JSONEncoder` key order is not stable between runs, so the JSON is compared as parsed objects.)
    func test_writtenList_staysReadableByTheOldAllOrNothingDecode() throws {
        let profiles = [
            ServerProfile(id: "v", name: "Vault"),
            ServerProfile(id: "g", name: "Home", baseUrl: "https://nc.example", username: "u",
                          deviceId: "d", profileType: .gpodder, authMethod: .loginFlow),
            ServerProfile(id: "p", name: "Sync", baseUrl: "https://sync.example", username: "e@x",
                          profileType: .yourpodsPro, proProfileName: "work")
        ]
        let written = try JSONEncoder().encode(profiles)

        let readBack = ServerProfile.decodeSavedList(written)
        XCTAssertEqual(readBack, profiles)

        let rewritten = try JSONEncoder().encode(readBack)
        let writtenJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? NSArray)
        let rewrittenJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: rewritten) as? NSArray)
        XCTAssertEqual(rewrittenJSON, writtenJSON)
        XCTAssertEqual(try JSONDecoder().decode([ServerProfile].self, from: rewritten), profiles)
    }

    /// The written shape, pinned against literals: the key names and raw values older builds read, and no key for a nil field.
    func test_writtenList_keepsTheKeysAndRawValuesOlderBuildsRead() throws {
        let profiles = [
            ServerProfile(id: "v", name: "Vault"),
            ServerProfile(id: "g", name: "Home", baseUrl: "https://nc.example", username: "u",
                          deviceId: "d", profileType: .gpodder, authMethod: .loginFlow),
            ServerProfile(id: "p", name: "Sync", baseUrl: "https://sync.example", username: "e@x",
                          profileType: .yourpodsPro, proProfileName: "work")
        ]
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profiles)) as? NSArray)
        let expected: NSArray = [
            ["id": "v", "name": "Vault", "deviceId": "yourpods-ios", "profileType": "gpodder",
             "proProfileName": "yourpodssync"],
            ["id": "g", "name": "Home", "baseUrl": "https://nc.example", "username": "u", "deviceId": "d",
             "profileType": "gpodder", "proProfileName": "yourpodssync", "storedAuthMethod": "loginFlow"],
            ["id": "p", "name": "Sync", "baseUrl": "https://sync.example", "username": "e@x", "deviceId": "yourpods-ios",
             "profileType": "yourpodsPro", "proProfileName": "work"]
        ]
        XCTAssertEqual(written, expected)
    }

    /// An entry an old build wrote before `profileType`, `proProfileName`, `deviceId` and `storedAuthMethod` existed
    /// still reads, with the same defaults as before.
    func test_legacyEntry_readsWithItsDefaults() throws {
        let profile = try XCTUnwrap(ServerProfile.decodeSavedList(Data(#"[{"id":"x","name":"Old"}]"#.utf8)).first)
        XCTAssertEqual(profile.id, "x")
        XCTAssertEqual(profile.profileType, .gpodder)
        XCTAssertEqual(profile.deviceId, "yourpods-ios")
        XCTAssertEqual(profile.proProfileName, "yourpodssync")
        XCTAssertNil(profile.storedAuthMethod)
        XCTAssertNil(profile.baseUrl)
    }

    func test_EDGE_dataThatIsNotAList_readsAsNoProfiles() {
        XCTAssertEqual(ServerProfile.decodeSavedList(Data(#"{"id":"a"}"#.utf8)), [])
        XCTAssertEqual(ServerProfile.decodeSavedList(Data("garbage".utf8)), [])
    }
}
