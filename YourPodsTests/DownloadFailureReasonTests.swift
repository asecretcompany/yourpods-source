// YourPodsTests/DownloadFailureReasonTests.swift
import XCTest
@testable import YourPods

/// Why a download failed, from the error or response.
final class DownloadFailureReasonTests: XCTestCase {

    func test_fromError_mapsTheCasesTheRowNames() {
        let cases: [(Error, DownloadFailureReason?)] = [
            (URLError(.notConnectedToInternet), .noConnection),
            (URLError(.networkConnectionLost), .noConnection),
            (URLError(.dataNotAllowed), .noConnection),
            (URLError(.timedOut), .timedOut),
            (URLError(.userAuthenticationRequired), .needsPassword),
            (URLError(.cancelled), nil),
            (NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError), .notEnoughStorage),
            (NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)), .notEnoughStorage),
            (NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                     userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))]),
             .notEnoughStorage),
            (URLError(.badServerResponse), .other),
            (CancellationError(), nil),
        ]
        for (error, expected) in cases {
            XCTAssertEqual(DownloadFailureReason.from(error: error), expected, "\(error)")
        }
    }

    func test_fromHTTPStatus() {
        XCTAssertEqual(DownloadFailureReason.from(httpStatus: 401), .needsPassword)
        XCTAssertEqual(DownloadFailureReason.from(httpStatus: 403), .needsPassword)
        XCTAssertEqual(DownloadFailureReason.from(httpStatus: 404), .serverRefused(statusCode: 404))
        XCTAssertEqual(DownloadFailureReason.from(httpStatus: 503), .serverRefused(statusCode: 503))
    }

    func test_message_namesTheStatusCode() {
        XCTAssertTrue(DownloadFailureReason.serverRefused(statusCode: 404).message.contains("404"))
        XCTAssertFalse(DownloadFailureReason.noConnection.message.isEmpty)
    }
}
