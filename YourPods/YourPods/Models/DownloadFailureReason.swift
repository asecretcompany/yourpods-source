import Foundation

/// Why the last attempt at a download failed.
///
/// Persisted in the download's record so a failure still shows after a relaunch.
/// The mapping from errors and the message the Downloading row shows are in the extension below.
enum DownloadFailureReason: Codable, Sendable, Equatable {
    case noConnection
    case timedOut
    case needsPassword
    case serverRefused(statusCode: Int)
    case notEnoughStorage
    case interrupted
    case other
}

extension DownloadFailureReason {
    /// The reason for a transfer error, or nil when the transfer was cancelled on purpose
    /// (pause, Download Now, Cancel), which is not a failure.
    static func from(error: Error) -> DownloadFailureReason? {
        if error is CancellationError { return nil }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCancelled: return nil
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
                return .noConnection
            case NSURLErrorTimedOut: return .timedOut
            case NSURLErrorUserAuthenticationRequired: return .needsPassword
            default: break
            }
        }
        if (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)) {
            return .notEnoughStorage
        }
        // A full disk often arrives wrapped in a generic write error, with the real cause underneath.
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error,
           let reason = from(error: underlying), reason != .other {
            return reason
        }
        return .other
    }

    /// The reason for a refused (non-2xx) response.
    static func from(httpStatus: Int) -> DownloadFailureReason {
        httpStatus == 401 || httpStatus == 403 ? .needsPassword : .serverRefused(statusCode: httpStatus)
    }

    /// What the Downloading row says after "Failed:".
    var message: String {
        switch self {
        case .noConnection:
            String(localized: "No connection", comment: "Why a download failed: the device had no internet connection. Shown after 'Failed:' on the Downloads screen.")
        case .timedOut:
            String(localized: "Timed out", comment: "Why a download failed: the server took too long to answer. Shown after 'Failed:' on the Downloads screen.")
        case .needsPassword:
            String(localized: "Needs a password", comment: "Why a download failed: the podcast's feed requires a username and password. Shown after 'Failed:' on the Downloads screen.")
        case .serverRefused(let statusCode):
            String(localized: "downloads.failure.serverRefused", defaultValue: "Server refused (HTTP \(String(statusCode)))", comment: "Why a download failed: the podcast's server refused the request. Argument 1 is an HTTP status code such as 404, never translated. Shown after 'Failed:' on the Downloads screen.")
        case .notEnoughStorage:
            String(localized: "Not enough storage", comment: "Why a download failed: the device ran out of space. Shown after 'Failed:' on the Downloads screen.")
        case .interrupted:
            String(localized: "Interrupted", comment: "Why a download failed: the app was closed while it was downloading. Shown after 'Failed:' on the Downloads screen.")
        case .other:
            String(localized: "Download failed", comment: "Why a download failed, when no more specific reason is known. Shown after 'Failed:' on the Downloads screen.")
        }
    }
}
