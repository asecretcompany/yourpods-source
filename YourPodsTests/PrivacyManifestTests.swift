import XCTest

/// `YourPods/PrivacyInfo.xcprivacy` declares what the app sends off the device.
/// Ultra's done marks tell the YourPods server which moments and topics a listener played to the end, and the
/// requests that open an episode's Ultra results send its feed address and identifier: that is product interaction and
/// other usage data, linked to the account, used for the app's function only.
///
/// Read from the source file, as the other source-scanning tests do, so the test sees what the next archive will ship.
/// Only the collected data types and the two tracking keys are pinned; the other entries are left alone.
final class PrivacyManifestTests: XCTestCase {

    private func manifest() throws -> [String: Any] {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.appendPathComponent("YourPods/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                             "the manifest must be a dictionary at the top level")
    }

    private func collected(_ type: String) throws -> [[String: Any]] {
        let all = try XCTUnwrap(try manifest()["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        return all.filter { $0["NSPrivacyCollectedDataType"] as? String == type }
    }

    func test_ultraDoneMarks_areDeclaredAsProductInteractionAndOtherUsageData_linkedNotTracking_forAppFunctionalityOnly() throws {
        for name in ["ProductInteraction", "OtherUsageData"] {
            let type = "NSPrivacyCollectedDataType\(name)"
            let entries = try collected(type)

            XCTAssertEqual(entries.count, 1, "\(type) is declared exactly once")
            let entry = try XCTUnwrap(entries.first, "\(type) is not declared")
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true, "\(type): linked to the user's account")
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false, "\(type): not used for tracking")
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
                           ["NSPrivacyCollectedDataTypePurposeAppFunctionality"], "\(type): App Functionality and nothing else")
        }
    }

    /// Ultra ratings: a thumbs up or down and an optional written reason are content the listener
    /// writes, linked to the account. They come back on the listener's other devices (App Functionality) and are read to improve Ultra
    /// (Analytics, in Apple's sense: understanding how well a feature works). Never tracking.
    func test_ultraRatings_areDeclaredAsOtherUserContent_linkedNotTracking_forAppFunctionalityAndAnalytics() throws {
        let type = "NSPrivacyCollectedDataTypeOtherUserContent"
        let entries = try collected(type)
        XCTAssertEqual(entries.count, 1, "\(type) is declared exactly once")
        let entry = try XCTUnwrap(entries.first, "\(type) is not declared")
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true, "\(type): linked to the user's account")
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false, "\(type): not used for tracking")
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
                       ["NSPrivacyCollectedDataTypePurposeAppFunctionality", "NSPrivacyCollectedDataTypePurposeAnalytics"],
                       "\(type): App Functionality and Analytics")
    }

    func test_theManifest_stillSaysNothingIsTracked() throws {
        let manifest = try manifest()
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        let domains = try XCTUnwrap(manifest["NSPrivacyTrackingDomains"] as? [Any], "NSPrivacyTrackingDomains must be an array")
        XCTAssertEqual(domains.count, 0, "no tracking domains")
    }
}
