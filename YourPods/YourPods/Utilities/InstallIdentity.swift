import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

/// Per-install unique device identifier for action stamping.
///
/// Distinct from `profile.deviceId` (used for gpodder.net API path parameters)
/// and `proProfileName` (sync bucket). This ID identifies which physical device
/// generated an EpisodeAction, enabling correct cross-device conflict detection.
///
/// **Two live installs must never share one.** The same-device suppression in
/// `EpisodeActionSyncService` and `SyncStore` reads a matching stamp as proof that an
/// action and the local state came from the same place, and merges them with
/// `max(local, server)` instead of asking — so a shared identity turns genuine
/// cross-device disagreements into silent merges, which is precisely what the "Ask"
/// conflict setting exists to prevent.
enum InstallIdentity {
    static let installIdKey = "com.yourpods.installId"

    /// Fingerprint of the device the stored `installId` was minted on.
    ///
    /// `UserDefaults` travels in an iCloud/iTunes backup, so restoring one device's backup
    /// onto another hands the second device the first device's `installId`. The vendor
    /// identifier does **not** travel — it is derived from the device — so recording it
    /// beside the identity is what makes that case detectable.
    static let deviceFingerprintKey = "com.yourpods.installIdDeviceFingerprint"

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync")

    enum ReissueReason: String {
        case noIdentity
        case unknownProvenance
        case mintedOnAnotherDevice
    }

    enum Resolution: Equatable {
        case keep(String)
        case reissue(ReissueReason)
    }

    /// Whether a stored identity may still be used on this device.
    ///
    /// Pure so the whole table can be driven directly — the two interesting rows
    /// (a restored backup, and an upgrade with no recorded provenance) are otherwise only
    /// reachable by owning two phones.
    ///
    /// The two failure directions are not symmetric: a false reissue costs one conflict
    /// prompt, while a false keep silently merges a real cross-device disagreement, which
    /// the user never sees and cannot undo. So an *identifiable* device that does not match
    /// its stored fingerprint reissues.
    ///
    /// `currentFingerprint == nil` (before first unlock; any platform without a vendor
    /// identifier) is deliberately **not** a mismatch, and the asymmetry above is not why.
    /// A reissue there could not bind a fingerprint either, so it would never settle: every
    /// later locked-state read would mint again, and the install would permanently stop
    /// recognising its own actions. Pre-first-unlock reads are routine — that is when
    /// background sync runs — so this is churn we would actually incur, and it is strictly
    /// worse than the bounded, rare false keep. Hence `.keep`, regardless of what is stored.
    static func resolution(existingId: String?, storedFingerprint: String?, currentFingerprint: String?) -> Resolution {
        guard let existingId, !existingId.isEmpty else { return .reissue(.noIdentity) }
        guard let currentFingerprint else { return .keep(existingId) }
        guard let storedFingerprint else { return .reissue(.unknownProvenance) }
        return storedFingerprint == currentFingerprint ? .keep(existingId) : .reissue(.mintedOnAnotherDevice)
    }

    /// Per-install unique device identifier.
    /// Created once, persisted in UserDefaults.
    /// Includes device model for server-side debugging/analytics.
    static var installId: String {
        let defaults = UserDefaults.standard
        let fingerprint = currentDeviceFingerprint

        switch resolution(existingId: defaults.string(forKey: installIdKey),
                          storedFingerprint: defaults.string(forKey: deviceFingerprintKey),
                          currentFingerprint: fingerprint) {
        case .keep(let existing):
            return existing

        case .reissue(let reason):
            let newId = mintIdentity()
            defaults.set(newId, forKey: installIdKey)
            // Only bind when the device can actually be identified; an unbound identity is
            // re-examined on the next read rather than being trusted forever.
            if let fingerprint {
                defaults.set(fingerprint, forKey: deviceFingerprintKey)
            }
            if reason != .noIdentity {
                logger.info("Reissued install identity (\(reason.rawValue, privacy: .public)) — an identity is per device, and two installs sharing one would merge real cross-device conflicts without asking")
            }
            return newId
        }
    }

    /// What `installId` needs from `UIDevice`. `UIDevice` is main-actor isolated, but
    /// `installId` is read from every context (background sync runs before first unlock),
    /// so the main actor records these and every other context reads the record.
    private struct DeviceFacts: Sendable {
        let fingerprint: String?
        let modelShort: String
    }

    private static let deviceFacts = OSAllocatedUnfairLock<DeviceFacts?>(initialState: nil)

    /// Records the vendor identifier and device model. Call at launch and on every return to
    /// the foreground: the vendor identifier is nil before first unlock.
    @MainActor static func recordDeviceFacts() {
        #if os(iOS) || os(visionOS)
        recordDeviceFacts(fingerprint: UIDevice.current.identifierForVendor?.uuidString,
                          modelShort: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")
        #endif
    }

    /// Records explicit device facts. Tests use this to stand in for another device.
    static func recordDeviceFacts(fingerprint: String?, modelShort: String) {
        deviceFacts.withLock { $0 = DeviceFacts(fingerprint: fingerprint, modelShort: modelShort) }
    }

    private static func mintIdentity() -> String {
        let model = deviceModelShort
        let suffix = UUID().uuidString.prefix(8).lowercased()
        return "yourpods-\(model)-\(suffix)"
    }

    /// Identifies the physical device, or `nil` where no such value exists (before first
    /// unlock, before `recordDeviceFacts()` has run, and on platforms without a vendor
    /// identifier).
    static var currentDeviceFingerprint: String? {
        #if os(iOS) || os(visionOS)
        return deviceFacts.withLock { $0?.fingerprint }
        #else
        return nil
        #endif
    }

    /// Short device model name ("iPhone", "iPad", "Mac").
    private static var deviceModelShort: String {
        #if os(iOS) || os(visionOS)
        return deviceFacts.withLock { $0?.modelShort } ?? "iPhone"
        #elseif os(macOS)
        return "Mac"
        #elseif os(watchOS)
        return "Watch"
        #else
        return "ios"
        #endif
    }
}
