#if DEBUG
import Foundation
import os

/// DEBUG builds only: the simulator seam for the Ultra-only mode, set without its screen.
/// Launched with `-ultraOnlyMode on`, the app uses the one saved YourPods account for Ultra only; with `-ultraOnlyMode off` it clears
/// the mode. Either way the resolver does the work, so every rule it enforces for the screen holds here too. The mode is stored like
/// any other, so it stays until a launch with `off` (or the screen) clears it. Compiled out of Release.
enum UltraOnlyModeDebugHook {
    enum Request: Equatable {
        case on, off
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// The request named after `-ultraOnlyMode`, or nil when the flag is absent, last, or followed by anything but `on` or `off`.
    static func request(in arguments: [String] = ProcessInfo.processInfo.arguments) -> Request? {
        guard let flag = arguments.firstIndex(of: "-ultraOnlyMode"), arguments.indices.contains(flag + 1) else { return nil }
        switch arguments[flag + 1] {
        case "on": return .on
        case "off": return .off
        default: return nil
        }
    }

    /// Applies `request`. `on` names the one saved live YourPods profile; with none, or several, it logs and changes nothing, and a
    /// refusal by the resolver (the profile is the active one, a gPodder profile is on its server) is logged and changes nothing.
    @MainActor
    static func apply(_ request: Request, accounts: UltraAccountResolver, saved: [ServerProfile]) {
        switch request {
        case .off:
            logger.info("⟦ULTRA⟧ -ultraOnlyMode off: clearing the mode")
            accounts.clearUltraOnly()
        case .on:
            let candidates = saved.filter { $0.profileType == .yourpodsPro && !$0.isLocal }
            guard let profile = candidates.first, candidates.count == 1 else {
                logger.info("⟦ULTRA⟧ -ultraOnlyMode on ignored: \(candidates.count) saved YourPods profiles, it needs exactly one")
                return
            }
            do {
                try accounts.setUltraOnly(profileID: profile.id)
                logger.info("⟦ULTRA⟧ -ultraOnlyMode on: the saved YourPods profile is used for Ultra only")
            } catch {
                logger.info("⟦ULTRA⟧ -ultraOnlyMode on refused: \(String(describing: error), privacy: .public)")
            }
        }
    }
}
#endif
