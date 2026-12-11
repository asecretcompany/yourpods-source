import SwiftUI

/// Navigation capacity follows the current container rather than the device model.
enum NavigationPresentation: Equatable, Sendable {
    case compactTabs
    case sidebar

    static func resolve(isRegularWidth: Bool) -> NavigationPresentation {
        isRegularWidth ? .sidebar : .compactTabs
    }
    var capacity: Int? { self == .compactTabs ? NavLayout.phoneCap : nil }
}

private struct NavigationPresentationKey: EnvironmentKey {
    static let defaultValue: NavigationPresentation = .compactTabs
}

extension EnvironmentValues {
    var navigationPresentation: NavigationPresentation {
        get { self[NavigationPresentationKey.self] }
        set { self[NavigationPresentationKey.self] = newValue }
    }
}
