import Foundation
import AppKit
import os
import SwiftUI
import YourPodsAgentKit

enum MacAgentConfigurationFormat: String, CaseIterable, Identifiable, Hashable {
    case visualStudioCode
    case openCode
    case mcpServers

    var id: String { rawValue }

    var title: String {
        switch self {
        case .visualStudioCode: String(localized: "agentAccess.format.vscode", defaultValue: "Visual Studio Code")
        case .openCode: String(localized: "agentAccess.format.openCode", defaultValue: "OpenCode 2.3")
        case .mcpServers: String(localized: "agentAccess.format.generic", defaultValue: "Generic mcpServers JSON")
        }
    }
}

struct MacAgentSettingsAvailability {
    let isUnlocked: Bool
    let isEnabled: Bool

    var canEnable: Bool { !isEnabled && isUnlocked }
    var canDisable: Bool { isEnabled }
    var canPair: Bool { isEnabled && isUnlocked }
    var canAddOptionalGrant: Bool { isEnabled && isUnlocked }
    var canRemoveOptionalGrant: Bool { isEnabled && isUnlocked }
    var canRevoke: Bool { true }
    var shouldOfferMacExtras: Bool { !isUnlocked }
}

enum MacAgentConfigurationFormatter {
    static func render(_ configurationJSON: String, for format: MacAgentConfigurationFormat) throws -> String? {
        guard let data = configurationJSON.data(using: .utf8),
              let command = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let executable = command["command"] as? String,
              let arguments = command["args"] as? [String],
              let environment = command["env"] as? [String: String] else { return nil }
        let server: [String: Any]
        let root: [String: Any]
        switch format {
        case .visualStudioCode:
            server = ["type": "stdio", "command": executable, "args": arguments, "env": environment]
            root = ["servers": ["yourpods": server]]
        case .openCode:
            server = ["type": "local", "command": [executable] + arguments, "environment": environment]
            root = ["mcp": ["servers": ["YourPods": server]]]
        case .mcpServers:
            server = ["command": executable, "args": arguments, "env": environment]
            root = ["mcpServers": ["yourpods": server]]
        }
        let formatted = try JSONSerialization.data(withJSONObject: root,
                                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(data: formatted, encoding: .utf8)
    }
}

@MainActor
protocol MacAgentConfigurationPasteboard: AnyObject {
    func prepareForConfigurationWrite()
    func writeConfiguration(_ value: String) -> Bool
}

extension NSPasteboard: MacAgentConfigurationPasteboard {
    func prepareForConfigurationWrite() {
        prepareForNewContents(with: .currentHostOnly)
    }

    func writeConfiguration(_ value: String) -> Bool {
        setString(value, forType: .string)
    }
}

enum MacAgentConfigurationClipboard {
    @MainActor
    static func copy(_ configuration: String, to pasteboard: any MacAgentConfigurationPasteboard) -> Bool {
        pasteboard.prepareForConfigurationWrite()
        return pasteboard.writeConfiguration(configuration)
    }
}

extension MacAgentIssuedConnection: Identifiable {}

struct MacAgentAccessSettings: View {
    private static let logger = Logger(subsystem: "com.yourpods", category: "MacAgentConnections")
    @Environment(MacAgentConnections.self) private var agentConnections: MacAgentConnections?
    @Environment(MacFeatureGate.self) private var featureGate
    @Environment(MacUnlockPresenter.self) private var unlockPresenter
    @Environment(SettingsManager.self) private var settingsManager
    @State private var connectionName = ""
    @State private var issuedConfiguration: MacAgentIssuedConnection?
    @State private var issuedAuthorityRevision: UUID?
    @State private var revokeCandidate: UUID?
    @State private var errorPresented = false

    private var availability: MacAgentSettingsAvailability {
        .init(isUnlocked: featureGate.isMacUnlocked, isEnabled: agentConnections?.isEnabled == true)
    }

    var body: some View {
        Form {
            LocalAgentAccessOverview(isUnlocked: featureGate.isMacUnlocked,
                                     openMacExtras: { unlockPresenter.requestMacUnlock(from: .settingsWindow) })
            LocalAgentAccessControls(connections: agentConnections, availability: availability,
                                     name: $connectionName, create: createConnection,
                                     setEnabled: setEnabled)
            if let agentConnections {
                LocalAgentConnectionList(connections: agentConnections.connections,
                                         activeProfileIDs: Set(agentConnections.connections
                                            .filter(agentConnections.isCurrentProfile).map(\.id)),
                                         availability: availability, renew: renewConnection,
                                         revoke: { revokeCandidate = $0 },
                                         setGrant: setGrant)
            } else {
                Section {
                    Label("agentAccess.unavailable", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $issuedConfiguration, onDismiss: { issuedAuthorityRevision = nil }) { receipt in
            MacAgentConfigurationSheet(receipt: receipt, featureGate: featureGate)
        }
        .onChange(of: featureGate.isMacUnlocked) { _, unlocked in
            if !unlocked { issuedConfiguration = nil }
        }
        .onChange(of: agentConnections?.isEnabled) { _, enabled in
            if enabled != true { issuedConfiguration = nil }
        }
        .onChange(of: agentConnections?.connections) { _, rows in
            if let receipt = issuedConfiguration, rows?.contains(where: { $0.id == receipt.id }) != true {
                issuedConfiguration = nil
                issuedAuthorityRevision = nil
            }
        }
        .onChange(of: agentConnections?.configurationAuthorityRevision) { _, revision in
            if let issuedAuthorityRevision, revision != issuedAuthorityRevision {
                issuedConfiguration = nil
                self.issuedAuthorityRevision = nil
            }
        }
        .onChange(of: settingsManager.activeProfileId) { _, _ in issuedConfiguration = nil }
        .confirmationDialog("agentAccess.revoke.confirm", isPresented: Binding(
            get: { revokeCandidate != nil }, set: { if !$0 { revokeCandidate = nil } }),
            presenting: revokeCandidate) { id in
                Button("agentAccess.revoke", role: .destructive) {
                    revokeConnection(id)
                    revokeCandidate = nil
                }
                Button("Cancel", role: .cancel) { revokeCandidate = nil }
            } message: { _ in
                Text("agentAccess.revoke.message")
            }
        .alert("agentAccess.error.title", isPresented: $errorPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("agentAccess.error.message")
        }
    }

    private func createConnection() {
        guard availability.canPair, let agentConnections else { return }
        do {
            let receipt = try agentConnections.createConnection(label: connectionName)
            issuedAuthorityRevision = agentConnections.configurationAuthorityRevision
            issuedConfiguration = receipt
            connectionName = ""
        } catch { failed("create connection", error) }
    }

    private func setEnabled(_ value: Bool) {
        guard let agentConnections else { return }
        do { try agentConnections.setEnabled(value) }
        catch { failed(value ? "turn on" : "turn off", error) }
    }

    private func renewConnection(_ id: UUID) {
        guard featureGate.isMacUnlocked, let agentConnections else { return }
        do {
            let receipt = try agentConnections.renewConnection(id: id)
            issuedAuthorityRevision = agentConnections.configurationAuthorityRevision
            issuedConfiguration = receipt
        }
        catch { failed("renew connection", error) }
    }

    private func revokeConnection(_ id: UUID) {
        guard let agentConnections else { return }
        do { try agentConnections.revokeConnection(id: id) }
        catch { failed("revoke connection", error) }
    }

    private func setGrant(_ grant: AgentGrant, enabled: Bool, connectionID: UUID) {
        guard availability.canAddOptionalGrant, let agentConnections else { return }
        do { try agentConnections.setGrant(grant, enabled: enabled, connectionID: connectionID) }
        catch { failed("change grant", error) }
    }

    /// The alert says only that the change wasn't saved; the log names the error, which carries no secret.
    private func failed(_ action: String, _ error: any Error) {
        Self.logger.error("⟦agent⟧ \(action, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        errorPresented = true
    }
}

private struct LocalAgentAccessOverview: View {
    let isUnlocked: Bool
    let openMacExtras: () -> Void

    var body: some View {
        Section {
            Text("agentAccess.description")
            Text("agentAccess.accountRequirement")
            Text("agentAccess.providerWarning")
                .foregroundStyle(.secondary)
            if !isUnlocked {
                VStack(alignment: .leading, spacing: 10) {
                    Label("agentAccess.macExtrasRequired", systemImage: "lock")
                    Button("macUnlock.title", action: openMacExtras)
                        .accessibilityHint("agentAccess.macExtrasHint")
                }
            }
        } header: {
            Text("agentAccess.title")
        }
    }
}

private struct LocalAgentAccessControls: View {
    let connections: MacAgentConnections?
    let availability: MacAgentSettingsAvailability
    @Binding var name: String
    let create: () -> Void
    let setEnabled: (Bool) -> Void

    var body: some View {
        Section("agentAccess.accessHeader") {
            Toggle("agentAccess.enabled", isOn: Binding(
                get: { connections?.isEnabled == true },
                set: { value in setEnabled(value) }))
                .disabled(connections == nil || (availability.isEnabled ? !availability.canDisable : !availability.canEnable))
                .accessibilityHint("agentAccess.enabledHint")
            Text(availability.isEnabled ? "agentAccess.enabledDetail" : "agentAccess.disabledDetail")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Section("agentAccess.connectionsHeader") {
            TextField("agentAccess.connectionName", text: $name)
                .accessibilityHint("agentAccess.connectionNameHint")
            Button("agentAccess.create", action: create)
                .disabled(connections == nil || !availability.canPair || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityHint("agentAccess.createHint")
                .keyboardShortcut(.defaultAction)
        }
    }
}

private struct LocalAgentConnectionList: View {
    let connections: [AgentConnectionSummary]
    let activeProfileIDs: Set<UUID>
    let availability: MacAgentSettingsAvailability
    let renew: (UUID) -> Void
    let revoke: (UUID) -> Void
    let setGrant: (AgentGrant, Bool, UUID) -> Void

    var body: some View {
        Section("agentAccess.pairedHeader") {
            if connections.isEmpty {
                Text("agentAccess.noConnections")
                    .foregroundStyle(.secondary)
            }
            ForEach(connections) { connection in
                LocalAgentConnectionRow(connection: connection,
                                        isCurrentProfile: activeProfileIDs.contains(connection.id),
                                        availability: availability,
                                        renew: { renew(connection.id) },
                                        revoke: { revoke(connection.id) },
                                        setGrant: { grant, enabled in setGrant(grant, enabled, connection.id) })
            }
        }
    }
}

private struct LocalAgentConnectionRow: View {
    let connection: AgentConnectionSummary
    let isCurrentProfile: Bool
    let availability: MacAgentSettingsAvailability
    let renew: () -> Void
    let revoke: () -> Void
    let setGrant: (AgentGrant, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(connection.label).font(.headline).accessibilityAddTraits(.isHeader)
            if !isCurrentProfile {
                Label("agentAccess.otherProfile", systemImage: "person.crop.circle.badge.questionmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if !availability.isEnabled {
                Label("agentAccess.disabledConnectionStatus", systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Label("agentAccess.readLibrary", systemImage: "books.vertical")
                .accessibilityHint("agentAccess.readLibraryHint")
            Toggle("agentAccess.editUpNext", isOn: grantBinding(.editUpNext))
                .disabled(!rowAvailability.canAddOptionalGrant)
                .accessibilityLabel(String(localized: "agentAccess.a11y.connection.editUpNext",
                                           defaultValue: "\(connection.label): Edit Up Next",
                                           comment: "VoiceOver name of the Edit Up Next grant switch, with the paired agent's local connection name first."))
                .accessibilityHint("agentAccess.editUpNextHint")
            Toggle("agentAccess.controlPlayback", isOn: grantBinding(.controlPlayback))
                .disabled(!rowAvailability.canAddOptionalGrant)
                .accessibilityLabel(String(localized: "agentAccess.a11y.connection.controlPlayback",
                                           defaultValue: "\(connection.label): Control Playback",
                                           comment: "VoiceOver name of the Control Playback grant switch, with the paired agent's local connection name first."))
                .accessibilityHint("agentAccess.controlPlaybackHint")
            HStack {
                Button("agentAccess.renew", action: renew)
                    .disabled(!rowAvailability.canPair)
                    .accessibilityLabel(String(localized: "agentAccess.a11y.connection.renew",
                                               defaultValue: "\(connection.label): Renew configuration",
                                               comment: "VoiceOver name of the renew action, with the paired agent's local connection name first."))
                    .accessibilityHint("agentAccess.renewHint")
                Button("agentAccess.revoke", role: .destructive, action: revoke)
                    .accessibilityLabel(String(localized: "agentAccess.a11y.connection.revoke",
                                               defaultValue: "\(connection.label): Revoke",
                                               comment: "VoiceOver name of the revoke action, with the paired agent's local connection name first."))
                    .accessibilityHint("agentAccess.revokeHint")
            }
        }
        .padding(.vertical, 6)
    }

    private func grantBinding(_ grant: AgentGrant) -> Binding<Bool> {
        Binding(get: { connection.grants.contains(grant) }, set: { setGrant(grant, $0) })
    }

    private var rowAvailability: MacAgentSettingsAvailability {
        .init(isUnlocked: availability.isUnlocked && isCurrentProfile,
              isEnabled: availability.isEnabled && isCurrentProfile)
    }
}

private struct MacAgentConfigurationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var format: MacAgentConfigurationFormat = .visualStudioCode
    @State private var showCopyWarning = false
    @State private var copyComplete = false
    @State private var copyFailed = false
    let receipt: MacAgentIssuedConnection
    let featureGate: MacFeatureGate

    private var configuration: String? {
        try? MacAgentConfigurationFormatter.render(receipt.configurationJSON, for: format)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("agentAccess.configuration.description")
                    Text("agentAccess.configuration.secretWarning")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                }
                Section("agentAccess.configuration.formatHeader") {
                    Picker("agentAccess.configuration.format", selection: $format) {
                        ForEach(MacAgentConfigurationFormat.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    Text("agentAccess.configuration.regenerate")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    Button("agentAccess.configuration.copy") { showCopyWarning = true }
                        .disabled(!featureGate.isMacUnlocked || configuration == nil)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityHint("agentAccess.configuration.copyHint")
                        .alert("agentAccess.configuration.copyFailed.title", isPresented: $copyFailed) {
                            Button("OK", role: .cancel) {}
                        } message: {
                            Text("agentAccess.configuration.copyFailed.message")
                        }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("agentAccess.configuration.title")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 440)
        .confirmationDialog("agentAccess.configuration.confirmTitle", isPresented: $showCopyWarning) {
            Button("agentAccess.configuration.copy", role: .none, action: copyConfiguration)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("agentAccess.configuration.confirmMessage")
        }
        .alert("agentAccess.configuration.copied", isPresented: $copyComplete) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("agentAccess.configuration.copiedDetail")
        }
        .onChange(of: featureGate.isMacUnlocked) { _, isUnlocked in
            if !isUnlocked { dismiss() }
        }
    }

    private func copyConfiguration() {
        guard featureGate.isMacUnlocked, let configuration else { dismiss(); return }
        guard MacAgentConfigurationClipboard.copy(configuration, to: NSPasteboard.general) else {
            copyFailed = true
            return
        }
        AccessibilityNotification.Announcement(String(localized: "agentAccess.configuration.copied"))
            .post()
        copyComplete = true
    }
}
