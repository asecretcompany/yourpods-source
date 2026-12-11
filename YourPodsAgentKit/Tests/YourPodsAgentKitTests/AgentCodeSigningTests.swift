import Foundation
import Security
import Testing
@testable import YourPodsAgentKit

/// Local Agent Access could never be turned on in a TestFlight or App Store copy (26.11.0 on
/// TestFlight): every check pinned the leaf certificate's subject OU to the team, and Apple re-signs those
/// copies with certificates whose leaf says `OU=TESTFLIGHT` or has no OU at all.
struct AgentCodeSigningTests {
    /// Apple's distribution leaves, as their designated requirements name them: the App Store's
    /// (`1.2.840.113635.100.6.1.9`) and TestFlight's (`1.2.840.113635.100.6.1.25.1`, read from a TestFlight
    /// copy of the team's own app on 2026-12-06).
    @Test(arguments: [
        "certificate leaf[subject.OU] = \"8J4A664WXB\"",
        "certificate leaf[field.1.2.840.113635.100.6.1.9] exists",
        "certificate leaf[field.1.2.840.113635.100.6.1.25.1] exists",
    ])
    func requirementAdmitsTheTeamsCertificateAndApplesResigning(clause: String) throws {
        let text = AgentCodeSigning.requirementText()
        #expect(text.hasPrefix("anchor apple generic and ("), "\(text)")
        #expect(text.contains(clause), "\(text)")
    }

    @Test func requirementKeepsTheIdentifierAndHashPins() throws {
        let hash = String(repeating: "0f", count: 20)
        let text = AgentCodeSigning.requirementText(identifier: "com.asecretcompany.yourpods.mcp", hash: hash)
        #expect(text.hasSuffix(") and identifier \"com.asecretcompany.yourpods.mcp\" and cdhash H\"\(hash)\""), "\(text)")
        _ = try AgentCodeSigning.pinnedRequirement(identifier: "com.asecretcompany.yourpods.mcp", hash: hash)
        for text in [AgentCodeSigning.requirementText(),
                     AgentCodeSigning.requirementText(identifier: "com.asecretcompany.yourpods.mcp")] {
            var requirement: SecRequirement?
            #expect(SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess, "\(text)")
        }
    }

    /// Apple's distribution certificates sign every team's code, so the code directory's team identifier is
    /// what keeps another team's TestFlight or App Store app out.
    @Test(arguments: [
        (["teamid": "8J4A664WXB"], true),
        (["teamid": "6P9PN587KS"], false),
        (["teamid": "8j4a664wxb"], false),
        ([:], false),
    ] as [([String: String], Bool)])
    func teamIdentifierPinsTheTeam(info: [String: String], accepted: Bool) {
        #expect(AgentCodeSigning.isTeamCode(info) == accepted)
    }

    /// The check isn't vacuous: this ad-hoc signed test runner fails it.
    @Test func adHocCodeFailsValidation() throws {
        var code: SecStaticCode?
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        #expect(SecStaticCodeCreateWithPath(executable as CFURL, SecCSFlags(), &code) == errSecSuccess)
        let adHoc = try #require(code)
        #expect(throws: AgentTransportError.invalidConfiguration) { try AgentCodeSigning.validate(adHoc) }
        #expect(throws: AgentTransportError.invalidConfiguration) {
            try AgentCodeSigning.validate(adHoc, identifier: "com.asecretcompany.yourpods.mcp")
        }
    }
}
