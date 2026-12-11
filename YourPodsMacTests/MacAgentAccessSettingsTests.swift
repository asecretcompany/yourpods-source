import XCTest
import Observation
@testable import YourPods

@MainActor
final class MacAgentAccessSettingsTests: XCTestCase {
    func test_localAgentAccessIsAMacOnlySettingsRoute() {
        guard let pane = SettingsPane(rawValue: "localAgentAccess") else {
            XCTFail("Local Agent Access needs a dedicated SettingsPane")
            return
        }

        XCTAssertTrue(SettingsPane.macTabs.contains(pane))
        XCTAssertFalse(SettingsPane.visiblePhoneCategories(ultraEnabled: true).contains(pane))
        XCTAssertFalse(SettingsPane.all.shows(pane), "Local Agent Access is not a shared Settings form section")
        XCTAssertEqual(pane.title, "Local Agent Access")
    }

    func test_settingsTabRendersTheDedicatedMacAccessView() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: repository.appending(path: "YourPods/YourPods/Mac/MacSettingsWindow.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("pane == .localAgentAccess"))
        XCTAssertTrue(source.contains("MacAgentAccessSettings()"))
    }

    func test_lockedFreshStateCannotEnableOrPair_butCanRevokeAndOfferMacExtras() {
        let access = MacAgentSettingsAvailability(isUnlocked: false, isEnabled: false)

        XCTAssertFalse(access.canEnable)
        XCTAssertFalse(access.canPair)
        XCTAssertFalse(access.canAddOptionalGrant)
        XCTAssertTrue(access.canRevoke)
        XCTAssertTrue(access.shouldOfferMacExtras)
    }

    func test_liveDowngradeStillAllowsDisableAndRevokeButLocksGrantChanges() {
        let access = MacAgentSettingsAvailability(isUnlocked: false, isEnabled: true)

        XCTAssertTrue(access.canDisable)
        XCTAssertFalse(access.canPair)
        XCTAssertFalse(access.canAddOptionalGrant)
        XCTAssertFalse(access.canRemoveOptionalGrant)
        XCTAssertTrue(access.canRevoke)
        XCTAssertTrue(access.shouldOfferMacExtras)
    }

    func test_unlockedVaultHasMacAgentSettingsWithoutAccountTier() {
        let gate = MacFeatureGate(provider: OwnedMacUnlock(), debugOverride: false, isRunningTests: false)
        XCTAssertTrue(gate.isMacUnlocked)
        let vaultAccess = MacAgentSettingsAvailability(isUnlocked: gate.isMacUnlocked, isEnabled: true)
        XCTAssertTrue(vaultAccess.canPair)
        XCTAssertTrue(vaultAccess.canAddOptionalGrant)
        XCTAssertFalse(vaultAccess.shouldOfferMacExtras)
    }

    func test_vscodeAndGenericMCPConfigurationPreserveExecutablePathsWithSpaces() throws {
        let command = "/Volumes/External Apps/YourPods.app/Contents/MacOS/yourpods-mcp"
        let source = #"{"command":"/Volumes/External Apps/YourPods.app/Contents/MacOS/yourpods-mcp","args":[],"env":{"YOURPODS_MCP_CONNECTION":"12345678-1234-1234-1234-123456789012","YOURPODS_MCP_TOKEN":"fixture-token-never-real"}}"#

        let vscode = try XCTUnwrap(MacAgentConfigurationFormatter.render(source, for: .visualStudioCode))
        let vscodeRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(vscode.utf8)) as? [String: Any])
        let vscodeServers = try XCTUnwrap(vscodeRoot["servers"] as? [String: [String: Any]])
        let vscodeServer = try XCTUnwrap(vscodeServers["yourpods"])
        XCTAssertEqual(vscodeServer["type"] as? String, "stdio")
        XCTAssertEqual(vscodeServer["command"] as? String, command)

        let generic = try XCTUnwrap(MacAgentConfigurationFormatter.render(source, for: .mcpServers))
        let genericRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(generic.utf8)) as? [String: Any])
        let genericServers = try XCTUnwrap(genericRoot["mcpServers"] as? [String: [String: Any]])
        let genericServer = try XCTUnwrap(genericServers["yourpods"])
        XCTAssertNil(genericServer["type"])
        XCTAssertEqual(genericServer["command"] as? String, command)
        XCTAssertEqual((genericServer["args"] as? [String]), [])
        XCTAssertEqual((genericServer["env"] as? [String: String])?["YOURPODS_MCP_TOKEN"], "fixture-token-never-real")
    }

    func test_openCodeUsesItsLocalCommandArrayAndEnvironmentShape() throws {
        let command = "/Applications/YourPods Beta.app/Contents/MacOS/yourpods-mcp"
        let source = #"{"command":"/Applications/YourPods Beta.app/Contents/MacOS/yourpods-mcp","args":["--stdio"],"env":{"YOURPODS_MCP_CONNECTION":"fixture-id","YOURPODS_MCP_TOKEN":"fixture-token-never-real"}}"#
        let json = try XCTUnwrap(MacAgentConfigurationFormatter.render(source, for: .openCode))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let mcp = try XCTUnwrap(root["mcp"] as? [String: Any])
        let servers = try XCTUnwrap(mcp["servers"] as? [String: [String: Any]])
        let server = try XCTUnwrap(servers["YourPods"])
        XCTAssertEqual(server["type"] as? String, "local")
        XCTAssertEqual(server["command"] as? [String], [command, "--stdio"])
        XCTAssertEqual((server["environment"] as? [String: String])?["YOURPODS_MCP_TOKEN"], "fixture-token-never-real")
    }

    func test_settingsAndClipboardWarningsResolveInAllShippedLanguages() throws {
        let keys = ["agentAccess.title", "agentAccess.accountRequirement", "agentAccess.providerWarning",
                    "agentAccess.configuration.secretWarning", "agentAccess.configuration.confirmMessage",
                    "agentAccess.configuration.copyFailed.title", "agentAccess.configuration.copyFailed.message",
                    "agentAccess.a11y.connection.editUpNext", "agentAccess.a11y.connection.controlPlayback",
                    "agentAccess.a11y.connection.renew", "agentAccess.a11y.connection.revoke"]
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "Missing \(language).lproj")
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in keys {
                let resolved = bundle.localizedString(forKey: key, value: nil, table: nil)
                XCTAssertNotEqual(resolved, key, "Missing \(language) translation for \(key)")
            }
        }
    }

    func test_rejectedPasteboardWriteDoesNotReportSuccess() {
        let pasteboard = PasteboardStub(acceptsWrites: false)

        XCTAssertFalse(MacAgentConfigurationClipboard.copy("synthetic configuration", to: pasteboard))
        XCTAssertEqual(pasteboard.prepareCount, 1)
        XCTAssertEqual(pasteboard.lastWrittenValue, "synthetic configuration")
    }
}

@MainActor @Observable
private final class OwnedMacUnlock: MacUnlockStateProviding {
    var macUnlocked = true
    var channel: BuildChannel = .appStore
}

@MainActor
private final class PasteboardStub: MacAgentConfigurationPasteboard {
    let acceptsWrites: Bool
    private(set) var prepareCount = 0
    private(set) var lastWrittenValue: String?

    init(acceptsWrites: Bool) { self.acceptsWrites = acceptsWrites }

    func prepareForConfigurationWrite() { prepareCount += 1 }
    func writeConfiguration(_ value: String) -> Bool {
        lastWrittenValue = value
        return acceptsWrites
    }
}
