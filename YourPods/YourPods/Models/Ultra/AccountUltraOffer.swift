import Foundation
import os

/// What `GET /account/ultra` tells the app about buying and holding Ultra: only the fields the in-app purchase reads.
/// The web checkout reads the rest of the body (price, allowance copy, plan dates), and this model does not carry them.
///
/// Decoded by hand, because the server grows this body additively and an old server lacks the newer fields: a missing,
/// null or wrong-typed field is nil (`false` for `cancelAtPeriodEnd`), and an unknown string stays a string. Only a body
/// that is not a JSON object throws.
struct AccountUltraOffer: Sendable, Equatable {
    /// Whether an App Store build may sell Ultra. Absent on an old server.
    let appStoreSalesOpen: Bool?
    /// Whether this account's sandbox purchases count, so a TestFlight or Xcode build may sell it.
    let appStoreSandboxOk: Bool?
    /// How the account is Pro today: `"stripe"`, `"app_store"`, `"other"`, a value this build does not know, or nil (not Pro).
    let proVia: String?
    /// The account's Ultra subscription, nil when it has none.
    let subscription: Subscription?
    /// Whether the account has any Ultra history to delete (the sync contract `ultraHistory`), a lapsed account included. The server
    /// sends `true` or nothing, never `false`: nil means no history, or an older server.
    var ultraHistory: Bool? = nil
    /// Whether an App Store build may sell the Ultra yearly plan as well as the monthly one. The
    /// server sends `true` or nothing, and only `true` opens it: absent, null or a value of another type is nil, meaning no yearly plan.
    var appStoreYearlyOpen: Bool? = nil
    /// Whether this account's sandbox Pro purchase counts on the server, so a TestFlight build may sell it Pro. Only `true` sells; absent (an older server), null or another type is nil and sells nothing. It is
    /// its own rule: `appStoreSandboxOk` is Ultra's.
    var appStoreSandboxProOk: Bool? = nil

    struct Subscription: Sendable, Equatable {
        /// The status the server reports, for example `"active"` or `"past_due"`; a value this build does not know is kept as it is.
        let status: String?
        /// When the subscription renews, or ends when `cancelAtPeriodEnd`.
        let renewsAt: Date?
        let cancelAtPeriodEnd: Bool
        /// Who bills it: `"stripe"`, `"app_store"`, a value this build does not know, or nil on an old server.
        let via: String?
        /// Where the account manages it: an `https` link with a host, else nil.
        let manageUrl: URL?
    }
}

private let ultraOfferLogger = Logger(subsystem: "com.yourpods", category: "ultra")

/// The value at `key`, or nil when it is absent, null or of another type. A present value of the wrong type is logged, so a
/// server that changed a field's type is visible in the log rather than silent.
private func lenient<Key: CodingKey, Value: Decodable>(_ container: KeyedDecodingContainer<Key>, _ type: Value.Type,
                                                       _ key: Key) -> Value? {
    do {
        return try container.decodeIfPresent(type, forKey: key)
    } catch {
        ultraOfferLogger.debug("⟦ULTRA⟧ /account/ultra: `\(key.stringValue, privacy: .public)` is not a \(String(describing: type), privacy: .public); treating it as unknown")
        return nil
    }
}

extension AccountUltraOffer: Decodable {
    private enum CodingKeys: String, CodingKey {
        case appStoreSalesOpen, appStoreSandboxOk, proVia, subscription, ultraHistory, appStoreYearlyOpen, appStoreSandboxProOk
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(appStoreSalesOpen: lenient(container, Bool.self, .appStoreSalesOpen),
                  appStoreSandboxOk: lenient(container, Bool.self, .appStoreSandboxOk),
                  proVia: lenient(container, String.self, .proVia),
                  subscription: lenient(container, Subscription.self, .subscription))
        ultraHistory = lenient(container, Bool.self, .ultraHistory)
        appStoreYearlyOpen = lenient(container, Bool.self, .appStoreYearlyOpen)
        appStoreSandboxProOk = lenient(container, Bool.self, .appStoreSandboxProOk)
    }
}

extension AccountUltraOffer.Subscription: Decodable {
    private enum CodingKeys: String, CodingKey {
        case status, renewsAt, cancelAtPeriodEnd, via, manageUrl
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(status: lenient(container, String.self, .status),
                  renewsAt: UltraTime.parse(lenient(container, String.self, .renewsAt)),
                  cancelAtPeriodEnd: lenient(container, Bool.self, .cancelAtPeriodEnd) ?? false,
                  via: lenient(container, String.self, .via),
                  manageUrl: Self.httpsLink(lenient(container, String.self, .manageUrl)))
    }

    /// The manage link, kept only when it is an `https` URL with a host (the scheme in any case). The Settings pane opens it in the
    /// browser, so `http`, a script or app scheme, a bare word and an address with no host all read as no link.
    private static func httpsLink(_ text: String?) -> URL? {
        guard let text, !text.isEmpty else { return nil }
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty else {
            ultraOfferLogger.debug("⟦ULTRA⟧ /account/ultra: `manageUrl` is not an https link with a host; treating it as no link")
            return nil
        }
        return url
    }
}
