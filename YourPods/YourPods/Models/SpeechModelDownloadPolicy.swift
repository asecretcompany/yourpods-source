import Foundation

enum SpeechModelDownloadDecision: Equatable, Sendable {
    case proceed
    case ask(languageName: String)
}

enum SpeechModelDownloadPolicy {
    /// Ask only for a missing model and only where a tapped download would ask.
    static func decide(modelToDownload: Locale?, displayLocale: Locale, policy: AutoDownloadNetworkPolicy,
                       isExpensive: Bool, isConnected: Bool, platform: DevicePlatform) -> SpeechModelDownloadDecision {
        guard let modelToDownload,
              DownloadRoute.decide(origin: .tapped, policy: policy, isExpensive: isExpensive,
                  isConnected: isConnected, platform: platform) == .ask else { return .proceed }
        let code = modelToDownload.language.languageCode?.identifier ?? modelToDownload.identifier
        return .ask(languageName: displayLocale.localizedString(forLanguageCode: code) ?? code)
    }
}
