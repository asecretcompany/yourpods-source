import Foundation
import FirebaseCore
import FirebaseAppCheck

/// Chooses the App Check attestation provider per platform:
/// App Attest on iOS, DeviceCheck on macOS, Debug on the Simulator.
/// Register via `AppCheck.setAppCheckProviderFactory(_:)` BEFORE `FirebaseApp.configure()`.
final class ShareAppCheckProviderFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> AppCheckProvider? {
        #if targetEnvironment(simulator)
        return AppCheckDebugProvider(app: app)
        #elseif os(macOS)
        return DeviceCheckProvider(app: app)
        #else
        // App Attest unconditionally on device: the iOS floor is 18, so the old
        // `#available(iOS 14.0, *)` guard and its DeviceCheck fallback were
        // unreachable. macOS still takes DeviceCheck, above.
        return AppAttestProvider(app: app)
        #endif
    }
}
