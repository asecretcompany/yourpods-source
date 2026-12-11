import Foundation
import os
import Security

/// Which signatures count as the team's own code, for the app, its embedded helper, and either one as a socket peer.
///
/// A copy built in Xcode, or exported with a Developer ID or Apple Distribution certificate, is signed by a leaf
/// whose subject OU is the team. Apple re-signs every TestFlight and App Store copy with its own certificates:
/// TestFlight's leaf says `OU=TESTFLIGHT` and the App Store's has no OU. A team pin on the OU alone therefore
/// refused every copy a listener can install, and Local Agent Access could not be turned on outside Xcode.
/// Those leaves carry Apple's distribution markers instead, and Apple writes the developer's team into the code
/// directory when it re-signs, so `validate` keeps the team pin for them.
enum AgentCodeSigning {
    static let team = "8J4A664WXB"
    /// The leaf extension on the certificate Apple signs Mac App Store copies with.
    static let appStoreLeafMarker = "1.2.840.113635.100.6.1.9"
    /// The leaf extension on the certificate Apple signs TestFlight copies with.
    static let testFlightLeafMarker = "1.2.840.113635.100.6.1.25.1"
    static let validityFlags = SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSStrictValidate)
    static let logger = Logger(subsystem: "com.yourpods", category: "AgentTransport")

    /// Code read from disk: valid under the team rule with strict, nested checking, and the team's by the code
    /// directory's team identifier. Returns its signing information (`kSecCSSigningInformation`).
    ///
    /// The rule alone admits any team's TestFlight or App Store code, so code without a cdhash pin is checked here
    /// and nowhere else.
    static func validate(_ code: SecStaticCode, identifier: String? = nil) throws -> [String: Any] {
        let label = identifier ?? "app"
        let status = SecStaticCodeCheckValidity(code, validityFlags, try requirement(identifier: identifier, hash: nil))
        guard status == errSecSuccess else {
            logger.error("⟦agent⟧ \(label, privacy: .public) signature refused: \(status, privacy: .public)")
            throw AgentTransportError.invalidConfiguration
        }
        let info = try signingInfo(code)
        guard isTeamCode(info) else {
            let found = info[kSecCodeInfoTeamIdentifier as String] as? String ?? "none"
            logger.error("⟦agent⟧ \(label, privacy: .public) team refused: \(found, privacy: .public)")
            throw AgentTransportError.invalidConfiguration
        }
        return info
    }

    /// The exact code `validate` accepted: its identifier and cdhash, which also fix its team.
    static func pinnedRequirement(identifier: String, hash: String) throws -> SecRequirement {
        try requirement(identifier: identifier, hash: hash)
    }

    static func requirementText(identifier: String? = nil, hash: String? = nil) -> String {
        var expression = "anchor apple generic and (certificate leaf[subject.OU] = \"\(team)\""
            + " or certificate leaf[field.\(appStoreLeafMarker)] exists"
            + " or certificate leaf[field.\(testFlightLeafMarker)] exists)"
        if let identifier { expression += " and identifier \"\(identifier)\"" }
        if let hash { expression += " and cdhash H\"\(hash)\"" }
        return expression
    }

    /// Apple's distribution certificates sign every team's code, so the requirement alone admits another team's
    /// TestFlight or App Store app. The code directory's team identifier is what pins those copies to ours.
    /// `signingInfo` is `SecCodeCopySigningInformation` output read with `kSecCSSigningInformation`.
    static func isTeamCode(_ signingInfo: [String: Any]) -> Bool {
        signingInfo[kSecCodeInfoTeamIdentifier as String] as? String == team
    }

    private static func requirement(identifier: String?, hash: String?) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(requirementText(identifier: identifier, hash: hash) as CFString,
                                             SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { throw AgentTransportError.invalidConfiguration }
        return requirement
    }
}
