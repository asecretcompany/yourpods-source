import os
import SwiftUI

/// The server form: Nextcloud signs in with Login Flow v2, with an app password as the fallback; gpodder.net
/// and other gPodder servers take a username and password. `SyncSetupFlow.submitServer` checks the connection before
/// anything is saved, and a failed check keeps the form as typed.
struct ServerFormScreen: View {
    let flow: SyncSetupFlow
    let kind: OwnServerKind

    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    @State private var profileName = ""
    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var deviceID = ""
    @State private var showManualEntry = false
    @State private var loginError: String?
    @State private var pendingForm: ServerForm?
    @State private var askWhereTheLibraryGoes = false
    @StateObject private var loginCoordinator = LoginFlowCoordinator()

    var body: some View {
        Form {
            Section {
                Text(SyncChoiceCopy.serverTitle(kind))
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(SyncChoiceCopy.serverLine(kind))
                    .foregroundStyle(.secondary)
            }
            Section {
                TextField("Profile Name", text: $profileName)
                TextField("Server URL", text: $serverURL,
                          prompt: Text(verbatim: kind == .gpodderNet ? "https://gpodder.net" : "https://cloud.example.com"))
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                if isInsecure { insecureWarning }
                if kind == .gpodderNet {
                    Text("Defaults to gpodder.net. Change this if you run your own gpodder.net-compatible server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Use the base URL of your Nextcloud or gPodder-compatible server.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if kind == .nextcloud {
                Section {
                    loginFlowButton
                } footer: {
                    Text("Opens your Nextcloud login page in a browser. Your credentials stay in the browser, never in this app.")
                }
                Section {
                    DisclosureGroup("Enter app password manually", isExpanded: $showManualEntry) {
                        credentialFields
                        deviceField
                        connectButton
                    }
                } footer: {
                    Text("For servers that don't support Login Flow, create an app password in Nextcloud → Settings → Security.")
                }
            } else {
                Section {
                    credentialFields
                    deviceField
                }
                Section { connectButton }
            }
            if let message = loginError ?? flow.errorMessage {
                Section { SyncSetupErrorLine(message: message) }
            }
        }
        #if os(macOS)
        // The Mac's default Form style is columns, which clips the labels.
        .formStyle(.grouped)
        #endif
        .onAppear(perform: prefill)
        .onChange(of: loginCoordinator.state) { _, state in handleLoginFlow(state) }
        .confirmationDialog(Text(SyncSetupCopy.mergeTitle), isPresented: $askWhereTheLibraryGoes,
                            titleVisibility: .visible) {
            Button { send(pendingForm, placement: .merge) } label: { Text(SyncSetupCopy.mergeMerge) }
            Button { send(pendingForm, placement: .separate) } label: { Text(SyncSetupCopy.mergeSeparate) }
            Button("Cancel", role: .cancel) { pendingForm = nil }
        } message: {
            Text(SyncSetupCopy.mergeMessage(destination: pendingForm?.host ?? ""))
        }
    }

    // MARK: - Fields

    @ViewBuilder private var credentialFields: some View {
        TextField("Username", text: $username)
            #if os(iOS)
            .textContentType(.username)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
        RevealableSecureField(label: kind == .nextcloud ? "App Password" : "Password", text: $password)
            .textContentType(.password)
    }

    @ViewBuilder private var deviceField: some View {
        TextField("Device ID", text: $deviceID)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
        Text("Identifies this device to the sync server.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var connectButton: some View {
        Button { submit(form(authMethod: .manual)) } label: {
            HStack {
                Text("Connect & Sync")
                if flow.isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Connecting…")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(!form(authMethod: .manual).isComplete || flow.isWorking)
    }

    private var isInsecure: Bool { serverURL.lowercased().hasPrefix("http://") }

    @ViewBuilder private var insecureWarning: some View {
        Label {
            Text("This URL uses HTTP. Your credentials and data will be sent unencrypted. We recommend using HTTPS for security.")
                .font(.caption)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        }
        if let suggested = URLSanitizer.suggestedHTTPSURL(serverURL) {
            Button { serverURL = suggested } label: {
                Label("Switch to HTTPS", systemImage: "lock.shield").font(.caption.bold())
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityHint("Replaces http with https in the server URL")
        }
    }

    // MARK: - Login Flow v2

    private var loginFlowButton: some View {
        Button(action: startLoginFlow) {
            HStack {
                switch loginCoordinator.state {
                case .initiating:
                    // The button's own accessibility label speaks for the state; the spinner is decoration.
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Connecting…")
                case .waitingForBrowser:
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Waiting for browser…")
                default:
                    Image(systemName: "person.badge.key.fill").accessibilityHidden(true)
                    Text("Sign in with Nextcloud")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(!canStartLoginFlow || flow.isWorking)
        .accessibilityLabel(loginCoordinator.state == .waitingForBrowser
                            ? "Waiting for browser login"
                            : (loginCoordinator.state == .initiating ? "Connecting…" : "Sign in with Nextcloud"))
        .accessibilityHint("Opens your Nextcloud login page in a browser window")
    }

    private var canStartLoginFlow: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && loginCoordinator.state != .initiating
            && loginCoordinator.state != .waitingForBrowser
    }

    private func startLoginFlow() {
        loginError = nil
        let sanitized = URLSanitizer.sanitize(serverURL)
        serverURL = sanitized
        loginCoordinator.startLoginFlow(serverURL: sanitized)
    }

    private func handleLoginFlow(_ state: LoginFlowCoordinator.State) {
        switch state {
        case .success(let server, let loginName, let appPassword):
            submit(ServerForm(kind: kind, profileName: profileName, serverURL: server, username: loginName,
                              password: appPassword, deviceID: deviceID, authMethod: .loginFlow))
        case .error(let message):
            loginError = message
        default:
            break
        }
    }

    // MARK: - Submitting

    private func form(authMethod: AuthMethod) -> ServerForm {
        ServerForm(kind: kind, profileName: profileName, serverURL: serverURL, username: username,
                   password: password, deviceID: deviceID, authMethod: authMethod)
    }

    /// Connect to Sync with podcasts in the library asks where it goes first.
    private func submit(_ form: ServerForm) {
        loginError = nil
        if flow.asksWhereTheLibraryGoes {
            pendingForm = form
            askWhereTheLibraryGoes = true
        } else {
            Task { await flow.submitServer(form) }
        }
    }

    private func send(_ form: ServerForm?, placement: LibraryPlacement) {
        guard let form else {
            Self.logger.debug("⟦setup⟧ the merge question was answered with no form pending: nothing to send")
            return
        }
        pendingForm = nil
        flow.placement = placement
        Task { await flow.submitServer(form) }
    }

    private func prefill() {
        if deviceID.isEmpty { deviceID = Self.defaultDeviceID }
        if kind == .gpodderNet, serverURL.isEmpty { serverURL = "https://gpodder.net" }
    }

    /// This device's name as a device id, as onboarding has always proposed it.
    private static var defaultDeviceID: String {
        #if os(iOS)
        UIDevice.current.name.replacingOccurrences(of: " ", with: "-").lowercased()
        #else
        Host.current().localizedName?.replacingOccurrences(of: " ", with: "-").lowercased() ?? "yourpods-mac"
        #endif
    }
}
