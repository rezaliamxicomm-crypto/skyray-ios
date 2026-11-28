import Foundation
import SkyRayCore
import UIKit

/// What only the app can do around a fetch (the fetch itself is Shared/SubscriptionImporter.swift, compiled into the tunnel too
/// since 3.1.0): this phone's code from the Keychain, the next background refresh, the words for an error.
extension SubscriptionImporter {
    /// This phone's code for the box: the Keychain's, else the one made from the vendor identifier and kept from then on (DeviceCodeStore).
    /// Main thread. The code is also left in the App Group (3.1.0), where the tunnel reads it for the fetches it makes by itself.
    static func phoneCode() -> String? {
        let code = DeviceCodeStore.code(fallback: DeviceCode.make(id: UIDevice.current.identifierForVendor?.uuidString, bundle: Bundle.main.bundleIdentifier ?? ""))
        if let code = code, !code.isEmpty {
            let store = SkyRayStore.appGroup()
            if store.deviceCode != code { store.deviceCode = code }
        }
        return code
    }

    /// After every stored subscription the app asks iOS for its next background refresh, at the header's interval.
    static func installAppHooks() {
        afterStore = { info in RefreshScheduler.schedule(after: info.updateIntervalMinutes ?? Etha.defaultUpdateMinutes) }
    }

    func message(for error: Error) -> String {
        switch error as? FetchError {
        case .expired: return L("sub.expired")
        case .devices: return L("devices.title")
        case .unknownLink: return L("link.notvalid")
        case .emptyBody, .noLines: return L("sub.empty")
        default: return L("net.unreachable")
        }
    }
}
