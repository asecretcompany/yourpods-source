import AppKit
import ObjectiveC
import XCTest
@testable import YourPods

/// macshell-8: `YourPodsApplication.reportException` is the one exception hook. An Objective-C load-time
/// swizzle of `-[NSApplication reportException:]` shipped in every Mac configuration, wrote exception text
/// to a file a second time and clobbered the Swift hook's write.
final class ExceptionHookTests: XCTestCase {
    /// Xcode's Main Thread Checker also wraps AppKit methods in test runs, so the check is "not our code",
    /// not "AppKit's own".
    func test_appKitReportExceptionImplementationIsNotReplacedByTheApp() throws {
        let method = try XCTUnwrap(class_getInstanceMethod(NSApplication.self, #selector(NSApplication.reportException(_:))))
        let implementation = unsafeBitCast(method_getImplementation(method), to: UnsafeRawPointer.self)
        var info = Dl_info()
        XCTAssertNotEqual(dladdr(implementation, &info), 0)
        let image = info.dli_fname.map { String(cString: $0) } ?? "unknown image"
        XCTAssertFalse(image.hasPrefix(Bundle.main.bundlePath), "NSApplication.reportException: is implemented by \(image)")
    }
    func test_principalClassStillOverridesReportExceptionAsTheSingleHook() {
        XCTAssertNotEqual(class_getInstanceMethod(YourPodsApplication.self, #selector(NSApplication.reportException(_:))),
                          class_getInstanceMethod(NSApplication.self, #selector(NSApplication.reportException(_:))))
    }
}
