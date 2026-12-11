import SwiftUI
import os

/// What the Change Password screen says when the server turns the request down.
///
/// Only the failures whose meaning on THIS screen differs from what the error
/// means generally get their own sentence; everything else keeps `userMessage`.
enum ChangePasswordErrorCopy {
    /// - `.forbidden`: a 403 here is the current password, not a lapsed subscription.
    /// - `.httpError(400)`: the weak-password rule (too common, or it matches the
    ///   account's email). It is never the length rule: `canSubmit` refuses a new
    ///   password under six characters before anything is sent, and a string of
    ///   six or more characters is at least six UTF-8 bytes, which is what the
    ///   server's `len` check counts. So no 400 that arrives here is "too short".
    static func message(for error: YourPodsProError) -> String {
        switch error {
        case .forbidden:
            return AccountErrorCopy.currentPasswordIncorrect
        case .httpError(400):
            return AccountErrorCopy.passwordTooWeak
        default:
            // `userMessage` is non-optional and localized, so there is no `??`
            // fallback to reach. `.unauthorized` lands here and resolves to the
            // "session has expired" sentence.
            return error.userMessage
        }
    }
}

/// In-app password change for YourPods Sync accounts.
///
/// Sends `POST /account/change-password` with `currentPassword` + `newPassword`.
/// The server verifies the current password and revokes all refresh tokens on success.
/// After a successful change, the user is signed out locally and must re-authenticate.
struct ChangePasswordView: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SubscriptionManager.self) private var subscriptionManager
    @Environment(\.dismiss) private var dismiss
    
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var isChanging = false
    @State private var errorMessage: String?
    @State private var showSuccess = false
    @State private var accountCleanup = AccountProfileCleanup()
    
    private let logger = Logger(subsystem: "com.yourpods", category: "ChangePassword")
    
    /// Called after a successful password change so the parent can handle sign-out.
    private let onPasswordChanged: (@MainActor () async throws -> Void)?
    /// The YourPods profile whose password changes; the active profile when nil.
    private let profile: ServerProfile?
    
    init(profile: ServerProfile? = nil, onPasswordChanged: (@MainActor () async throws -> Void)? = nil) {
        self.profile = profile
        self.onPasswordChanged = onPasswordChanged
    }
    
    private var passwordsMatch: Bool {
        !newPassword.isEmpty && newPassword == confirmPassword
    }
    
    private var newPasswordTooShort: Bool {
        !newPassword.isEmpty && newPassword.count < 6
    }
    
    private var canSubmit: Bool {
        !currentPassword.isEmpty &&
        !newPassword.isEmpty &&
        passwordsMatch &&
        !newPasswordTooShort &&
        !isChanging && !accountCleanup.needsLocalCleanup && !accountCleanup.isComplete
    }
    
    var body: some View {
        Form {
            if accountCleanup.needsLocalCleanup {
                Section {
                    Text("account.cleanup.passwordPending", comment: "Password change succeeded remotely, but this device still has its old local profile. Retry only finishes local removal; it does not change the password again.")
                    Button("Retry") { Task { await finishProfileCleanup() } }
                        .disabled(isChanging)
                }
            } else {
                Section {
                    RevealableSecureField(label: "Current Password", text: $currentPassword)
                        .textContentType(.password)
                        .accessibilityLabel("Current Password")
                } header: {
                    Text("Current Password")
                }
            
                Section {
                    RevealableSecureField(label: "New Password", text: $newPassword)
                        .textContentType(.newPassword)
                        .accessibilityLabel("New Password")
                
                    RevealableSecureField(label: "Confirm New Password", text: $confirmPassword)
                        .textContentType(.newPassword)
                        .accessibilityLabel("Confirm New Password")
                } header: {
                    Text("New Password")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if newPasswordTooShort {
                            Label("Password must be at least 6 characters", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        if !confirmPassword.isEmpty && !passwordsMatch {
                            Label("Passwords do not match", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                }

                Section {
                    Button {
                        Task { await changePassword() }
                    } label: {
                        HStack {
                            Spacer()
                            if isChanging {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Updating…")
                                    .fontWeight(.semibold)
                            } else {
                                Label("Update Password", systemImage: "lock.rotation")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canSubmit)
                    .accessibilityLabel("Update Password")
                    #if os(macOS)
                    .accessibilityHint(canSubmit ? "Changes your password" : "Fill in all fields to enable")
                    #else
                    .accessibilityHint(canSubmit ? "Double-tap to change your password" : "Fill in all fields to enable")
                    #endif
                }
            }
        }
        .navigationTitle("Change Password")
        #if os(iOS)
        .inlineNavigationBarTitle()
        .scrollDismissesKeyboard(.interactively)
        #endif
        .alert("Password Updated", isPresented: $showSuccess) {
            Button("OK") {
                Task { await finishProfileCleanup() }
            }
        } message: {
            Text("Your password has been changed. Please sign in again with your new password.")
        }
    }
    
    private func changePassword() async {
        guard !isChanging, !accountCleanup.needsLocalCleanup, !accountCleanup.isComplete else { return }
        isChanging = true
        defer { isChanging = false }
        errorMessage = nil
        
        do {
            // Only the session is needed, and the server serves /account/* to a locked account, so a profile the Sync Unlock gate paused (no wired client) can still change its password.
            guard let proClient = SyncClientFactory.accountClient(
                wired: podcastManager.currentSyncClient,
                profile: profile ?? podcastManager.settingsManager?.activeProfile) else {
                errorMessage = AccountErrorCopy.notConnected
                return
            }
            
            try await accountCleanup.performRemote {
                try await proClient.changePassword(
                    currentPassword: currentPassword,
                    newPassword: newPassword
                )
            }
            
            logger.info("Password change succeeded — showing confirmation")
            
            // Sign out locally — the server has already revoked all tokens
            await FirebaseAuthProvider().signOut()
            subscriptionManager.signOut()
            
            showSuccess = true
        } catch let error as YourPodsProError {
            errorMessage = ChangePasswordErrorCopy.message(for: error)
            logger.error("Password change failed: \(error.localizedDescription)")
        } catch {
            if accountCleanup.needsLocalCleanup {
                // Confirmed remote success must not be presented as a failed password change.
                logger.info("Password changed; local profile cleanup remains pending")
            } else {
                errorMessage = AccountErrorCopy.unexpectedDetail(error.localizedDescription)
                logger.error("Password change failed: \(error.localizedDescription)")
            }
        }
    }
        
    private func finishProfileCleanup() async {
        guard !isChanging, accountCleanup.needsLocalCleanup else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            // Also needed when cancellation followed a confirmed server response before initial sign-out.
            await FirebaseAuthProvider().signOut()
            subscriptionManager.signOut()
            try await accountCleanup.finishLocal {
                try await onPasswordChanged?()
            }
            dismiss()
        } catch {
            logger.error("Password changed; local profile cleanup will retry: \(error.localizedDescription)")
        }
    }
}
