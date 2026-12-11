import SwiftUI

/// Email and password for a YourPods account: create one for Sync or for Pro, or sign in. Nothing
/// is shown about paying before the server has answered.
struct YourPodsAccountForm: View {
    let flow: SyncSetupFlow
    let intent: AccountIntent
    @State private var email = ""
    @State private var password = ""
    @State private var showDataTransparency = false
    // Read to seed the Data & Privacy sheet below: a Mac sheet is a window that inherits no environment. The screen reads this key for
    // its Ultra ratings row, and the store below for its Ultra rows, which draw for an active YourPods account.
    @Environment(\.ultraStore) private var ultraStore
    @Environment(EntitlementStore.self) private var entitlements: EntitlementStore?
    @Environment(\.savedListLibrary) private var savedListLibrary
    @State private var askWhereTheLibraryGoes = false

    private var isCreating: Bool { intent != .signIn }
    /// The listener picked Pro or Ultra before there was an account, so "start Pro/Ultra" is what comes after this form.
    private var chosePlan: Bool { intent == .createForPro || intent == .createForUltra }
    /// The line saying which plan starts once the account exists.
    private var planNext: LocalizedStringResource? {
        switch intent {
        case .createForPro: SyncSetupCopy.proNext
        case .createForUltra: SyncSetupCopy.ultraNext
        case .createForSync, .signIn: nil
        }
    }
    private var canSubmit: Bool {
        !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty && !flow.isWorking
    }

    var body: some View {
        layout
            .sheet(isPresented: $showDataTransparency) {
                NavigationStack {
                    DataTransparencyView()
                        // A sheet sits over the mini player; it must not reserve its height.
                        .environment(\.miniPlayerHeight, 0)
                        .environment(\.ultraStore, ultraStore)
                        .environment(entitlements)
                        .environment(\.savedListLibrary, savedListLibrary)
                        #if os(macOS)
                        .frame(minWidth: 480, minHeight: 560)
                        #endif
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { showDataTransparency = false }
                            }
                        }
                }
            }
            .confirmationDialog(Text(SyncSetupCopy.mergeTitle), isPresented: $askWhereTheLibraryGoes,
                                titleVisibility: .visible) {
                Button { send(.merge) } label: { Text(SyncSetupCopy.mergeMerge) }
                Button { send(.separate) } label: { Text(SyncSetupCopy.mergeSeparate) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(SyncSetupCopy.mergeMessage(destination: "YourPods"))
            }
    }

    #if os(macOS)
    /// The Mac's own layout: a Form's columns cut the labels off and pushed the fields to the window's edge,
    /// so the fields stack in one centered column under the icon.
    private var layout: some View {
        ScrollView {
            VStack(spacing: 20) {
                appIcon
                VStack(spacing: 6) {
                    title
                    if let next = planNext {
                        Text(next)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                VStack(spacing: 10) {
                    emailField
                    passwordField
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                if let message = flow.errorMessage { SyncSetupErrorLine(message: message) }
                submitButton
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                if chosePlan {
                    signInInstead
                        .buttonStyle(.link)
                }
                dataButton
                    .buttonStyle(.link)
                legal
                    .multilineTextAlignment(.center)
            }
            .padding(32)
            .frame(maxWidth: 400)
            .frame(maxWidth: .infinity)
        }
    }
    #else
    private var layout: some View {
        Form {
            Section {
                appIcon
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }
            Section {
                title
                if let next = planNext {
                    Text(next).foregroundStyle(.secondary)
                }
            }
            Section {
                emailField
                passwordField
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    dataButton
                    legal
                }
            }
            if let message = flow.errorMessage {
                Section { SyncSetupErrorLine(message: message) }
            }
            Section { submitButton }
            if chosePlan {
                Section { signInInstead }
            }
        }
    }
    #endif

    /// Centered under the Mac's centered column; leading in the iOS form's footer.
    #if os(macOS)
    private static let legalAlignment = HorizontalAlignment.center
    #else
    private static let legalAlignment = HorizontalAlignment.leading
    #endif

    private var appIcon: some View {
        Image("YourPodsLogo")
            .resizable()
            .scaledToFit()
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityLabel("YourPods app icon")
    }

    private var title: some View {
        Text(isCreating ? SyncSetupCopy.createTitle : SyncSetupCopy.signInTitle)
            .font(.title2.bold())
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }

    private var emailField: some View {
        TextField("Email", text: $email, prompt: Text("you@example.com"))
            #if os(iOS)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            #endif
            .textContentType(.emailAddress)
            .autocorrectionDisabled()
    }

    private var passwordField: some View {
        RevealableSecureField(label: isCreating ? "Create a password (6+ characters)" : "password", text: $password)
            .textContentType(isCreating ? .newPassword : .password)
    }

    private var dataButton: some View {
        Button { showDataTransparency = true } label: {
            Label("What data does YourPods Sync collect?", systemImage: "hand.raised")
                .font(.caption2.weight(.medium))
        }
    }

    private var legal: some View {
        VStack(alignment: Self.legalAlignment, spacing: 6) {
            Text(isCreating ? "By creating an account, you agree to our" : "By signing in, you agree to our")
            HStack(spacing: 4) {
                Link("Terms of Service", destination: AppURLs.termsOfService)
                Text(String(localized: "legal.termsAndPrivacy.conjunction",
                            defaultValue: "and",
                            comment: "Joins the two links in the row [Terms of Service] and [Privacy Policy]. It sits between two separately tappable links, so it cannot be folded into either one."))
                    .foregroundStyle(.secondary)
                Link("Privacy Policy", destination: AppURLs.privacyPolicy)
            }
        }
        .font(.caption2)
    }

    private var submitButton: some View {
        Button(action: submit) {
            HStack {
                Text(isCreating ? "Create Account" : "Sign In")
                if flow.isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Connecting…")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(!canSubmit)
    }

    /// For a listener who chose a plan and already has an account: the sign-in form, with the plan still remembered,
    /// so signing in does not ask them to pick the plan again.
    private var signInInstead: some View {
        Button { flow.signIn() } label: { Text(SyncChoiceCopy.yourPodsSignIn) }
            .disabled(flow.isWorking)
    }

    /// Connect to Sync with podcasts in the library asks where it goes first.
    private func submit() {
        if flow.asksWhereTheLibraryGoes {
            askWhereTheLibraryGoes = true
        } else {
            Task { await flow.submitAccount(email: email, password: password) }
        }
    }

    private func send(_ placement: LibraryPlacement) {
        flow.placement = placement
        Task { await flow.submitAccount(email: email, password: password) }
    }
}
