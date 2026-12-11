import Foundation
#if os(macOS)
import Security
#endif

/// The distribution channel this binary runs from, known without the network.
enum BuildChannel: String, Codable, Sendable, CaseIterable {
    /// A Debug build from Xcode.
    case development
    /// A TestFlight build: StoreKit answers from the sandbox and purchases are free.
    case testFlight
    /// An App Store build.
    case appStore
    /// Not known offline (a native Mac Release build without Apple's distribution signature). `EntitlementStore` settles it from
    /// the last verified `AppTransaction`'s environment.
    case unknown
}

/// The App Store receipt's URL, read through a protocol so the read raises no deprecation warning.
/// (`Bundle.appStoreReceiptURL` is deprecated from iOS 18 and macOS 15, and the `mac-build` gate fails on
/// any warning.) Only the URL's last path component is used; it is `sandboxReceipt` in TestFlight.
/// Nothing reads the receipt itself.
protocol AppStoreReceiptLocating {
    var appStoreReceiptURL: URL? { get }
}

extension Bundle: AppStoreReceiptLocating {}

/// Which Apple distribution certificate signed this binary. The native Mac app's receipt is named `receipt` in
/// TestFlight and the App Store alike, so the signature is what tells them apart offline. Apple signs a TestFlight
/// Mac build with its TestFlight Beta Distribution certificate and a Mac App Store build with its Mac App Store one;
/// each leaf carries its own Apple field (checked with `codesign -R` against a TestFlight build and two App Store apps).
/// A Developer ID, ad-hoc or Xcode build has neither.
enum MacDistributionSignature: Sendable {
    case testFlight, appStore, other

    static let testFlightRequirement = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists"
    static let appStoreRequirement = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists"
}

/// Reads `MacDistributionSignature` for the running binary.
protocol MacDistributionSignatureReading {
    var distributionSignature: MacDistributionSignature { get }
}

/// The running binary's signature. Only the native Mac app asks; elsewhere it answers `.other` without looking.
struct RunningCodeSignature: MacDistributionSignatureReading {
    var distributionSignature: MacDistributionSignature {
        #if os(macOS)
        if Self.satisfies(MacDistributionSignature.testFlightRequirement) { return .testFlight }
        if Self.satisfies(MacDistributionSignature.appStoreRequirement) { return .appStore }
        #endif
        return .other
    }

    #if os(macOS)
    /// Whether the running code satisfies `requirementText`. Any failure to ask answers false.
    private static func satisfies(_ requirementText: String) -> Bool {
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
    #endif
}

/// Decides the `BuildChannel` once, at launch.
enum BuildChannelProbe {
    /// Whether this binary was compiled with `DEBUG`.
    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// The channel of this binary.
    /// - Parameters:
    ///   - isDebugBuild: `DEBUG` builds are `.development` on every platform.
    ///   - platform: the native Mac app (`.mac`) is decided by `signature` in Release, and answers `.unknown`
    ///     when Apple's distribution signature is absent (a verified `AppTransaction` settles it later).
    ///   - receipt: `Bundle.main` in the app.
    ///   - signature: the running binary's distribution signature, read only for the native Mac app.
    static func channel(
        isDebugBuild: Bool = BuildChannelProbe.isDebugBuild,
        platform: SyncPlatform = .current,
        receipt: AppStoreReceiptLocating = Bundle.main,
        signature: MacDistributionSignatureReading = RunningCodeSignature()
    ) -> BuildChannel {
        if isDebugBuild { return .development }
        if platform == .mac {
            switch signature.distributionSignature {
            case .testFlight: return .testFlight
            case .appStore: return .appStore
            case .other: return .unknown
            }
        }
        guard let url = receipt.appStoreReceiptURL else { return .unknown }
        return url.lastPathComponent == "sandboxReceipt" ? .testFlight : .appStore
    }
}
