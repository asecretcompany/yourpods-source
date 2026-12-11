import XCTest
@testable import YourPods

/// With no YourPods account the app contacts only podcast feeds and Apple. Firebase App Check's
/// token auto-refresh contacted Google at every launch (launch audit, 2026-10-07), so it is off in the
/// Info.plist; App Check is still fetched on demand when a user shares.
final class FirebaseLaunchTrafficTests: XCTestCase {
    func test_appCheckTokenAutoRefresh_isOffInTheAppInfoPlist() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "FirebaseAppCheckTokenAutoRefreshEnabled") as? Bool, false)
    }
}
