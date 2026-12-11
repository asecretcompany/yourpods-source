// YourPods/YourPods/Views/Import/ImportAttentionView.swift
import os
import SwiftUI

/// One kind of problem and its shows, in the order Can't Add lists them.
struct ImportAttentionGroup: Identifiable, Equatable {
    enum Kind: CaseIterable {
        case needsPassword, unreachable, notFound, notAPodcast, unsupported
    }
    let kind: Kind
    let items: [ImportAttentionItem]
    var id: Kind { kind }

    /// A representative problem for the group's heading and action.
    var problem: ImportProblem {
        switch kind {
        case .needsPassword: return .needsPassword
        case .unreachable: return .unreachable
        case .notFound: return .notFound
        case .notAPodcast: return .notAPodcast
        case .unsupported: return .unsupportedLink(.spotify)
        }
    }
}

/// Can't Add: every show the import couldn't add, grouped by what to do about it. Every row can be dismissed.
///
/// Search for It and Try Again don't act: they report through `onSearch` and `onRetry` and close the sheet. The host acts once
/// this sheet is gone (M5), because Search may need to present a sheet of its own, and a retry opens a review the root presents.
struct ImportAttentionView: View {
    let importer: PodcastImporter
    let onSearch: (String?) -> Void
    let onRetry: () -> Void
    let addWithPassword: (String, String, String) async throws -> Void

    private static let logger = Logger(subsystem: "com.yourpods", category: "import")

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var passwordItem: ImportAttentionItem?

    init(importer: PodcastImporter, onSearch: @escaping (String?) -> Void, onRetry: @escaping () -> Void,
         addWithPassword: @escaping (String, String, String) async throws -> Void) {
        self.importer = importer
        self.onSearch = onSearch
        self.onRetry = onRetry
        self.addWithPassword = addWithPassword
    }

    static func groups(_ items: [ImportAttentionItem]) -> [ImportAttentionGroup] {
        ImportAttentionGroup.Kind.allCases.compactMap { groupKind in
            let members = items.filter { Self.kind(of: $0.problem) == groupKind }
            return members.isEmpty ? nil : ImportAttentionGroup(kind: groupKind, items: members)
        }
    }

    private static func kind(of problem: ImportProblem) -> ImportAttentionGroup.Kind {
        switch problem {
        case .needsPassword: return .needsPassword
        case .unreachable: return .unreachable
        case .notFound: return .notFound
        case .notAPodcast: return .notAPodcast
        case .unsupportedLink: return .unsupported
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(Self.groups(importer.attention)) { group in
                    Section {
                        ForEach(group.items) { item in
                            row(item)
                        }
                        if group.kind == .unreachable {
                            Button(ImportStrings.action(.unreachable)) {
                                onRetry()
                                dismiss()
                            }
                        }
                    } header: {
                        Text(ImportStrings.groupTitle(group.problem))
                    }
                }
            }
            .navigationTitle(ImportStrings.cantAddTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
            .sheet(item: $passwordItem) { item in
                if let url = item.candidate.feedURL {
                    ImportPasswordSheet(title: ImportStrings.title(for: item.candidate), feedURL: url) { username, password in
                        try await addWithPassword(url, username, password)
                        importer.dismissAttention(item.id)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func row(_ item: ImportAttentionItem) -> some View {
        // At accessibility sizes the show and its action stack, so the name isn't squeezed into a sliver.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(ImportStrings.title(for: item.candidate))
                Text(ImportStrings.reason(item.problem)).font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.problem != .unreachable {
                Button(ImportStrings.action(item.problem)) { act(on: item) }
                    .buttonStyle(.bordered)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ImportAccessibility.attentionRowLabel(title: ImportStrings.title(for: item.candidate), problem: item.problem))
        .accessibilityAction(named: ImportStrings.action(item.problem)) { act(on: item) }
        .accessibilityAction(named: ImportStrings.dismiss) { importer.dismissAttention(item.id) }
        .swipeActions {
            Button(ImportStrings.dismiss, role: .destructive) { importer.dismissAttention(item.id) }
        }
        .contextMenu {
            Button(ImportStrings.dismiss) { importer.dismissAttention(item.id) }
        }
    }

    private func act(on item: ImportAttentionItem) {
        switch item.problem {
        case .needsPassword:
            // The password sheet names the address the password goes to, so a show with none can't open it.
            guard item.candidate.feedURL != nil else {
                Self.logger.info("Import: a password was asked for a show with no address")
                return
            }
            passwordItem = item
        case .unreachable:
            // Report first, then close: the host retries from this sheet's onDismiss (M5).
            onRetry()
            dismiss()
        case .notFound, .notAPodcast, .unsupportedLink:
            // Report first, then close: the host runs the search from this sheet's onDismiss (M5).
            onSearch(ImportStrings.searchQuery(for: item.candidate))
            dismiss()
        }
    }
}

/// A private podcast's username and password, the same fields as Add Podcasts' Protected Feed card.
/// The password goes to the Keychain through `addSubscription(url:username:password:)`, never to a server.
struct ImportPasswordSheet: View {
    let title: String
    /// Where the password goes. The title comes from the imported file and can say anything, so the sheet shows this address's
    /// host beside it.
    let feedURL: String
    let add: (_ username: String, _ password: String) async throws -> Void

    /// The host a password typed for `feedURL` is sent to, lowercased: nil when the address has none. A name with a look-alike
    /// letter shows as its `xn--` form, which is what it is on the wire.
    static func host(for feedURL: String) -> String? {
        guard let host = URL(string: feedURL)?.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    /// What the sheet says when the add fails: the importer's own translated sentence for the failure. `RSSError`'s
    /// `localizedDescription` is hard-coded English. A refusal means the username and password just typed didn't work, so it
    /// doesn't say a password is needed.
    static func errorMessage(for error: Error) -> String {
        let problem = (error as? ImportProblem) ?? ImportProblem.classify(error)
        if problem == .needsPassword { return ImportStrings.wrongPassword }
        return ImportStrings.reason(problem)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var isAdding = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // One element, so VoiceOver reads the title and then where the password goes.
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline)
                        if let host = Self.host(for: feedURL) {
                            Text(host).font(.subheadline.weight(.semibold))
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    if URLSanitizer.isInsecure(feedURL) {
                        Label {
                            Text("Credentials will be sent unencrypted over HTTP. Use HTTPS for security.")
                                .font(.caption)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                        }
                    }
                    Text(ImportStrings.passwordDetail).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    TextField(ImportStrings.username, text: $username)
                        #if os(iOS)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    RevealableSecureField(label: "Password", text: $password)
                        .textContentType(.password)
                } footer: {
                    Text(ImportStrings.passwordStaysHere)
                }
                if let error {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            }
            .navigationTitle(ImportStrings.enterPassword)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton(LocalizedStringResource("import.review.cancel", defaultValue: "Cancel"),
                                          systemImage: "xmark", semantic: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    AdaptiveToolbarButton(LocalizedStringResource("import.password.add", defaultValue: "Add Podcast"),
                                          systemImage: "plus", semantic: .confirm) { Task { await submit() } }
                        .disabled(username.isEmpty || password.isEmpty || isAdding)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
    }

    private func submit() async {
        isAdding = true
        error = nil
        do {
            try await add(username, password)
            dismiss()
        } catch is CancellationError {
            // A cancelled subscribe stored nothing and is not an error to show.
        } catch {
            let message = Self.errorMessage(for: error)
            self.error = message
            AccessibilityNotification.Announcement(message).post()
        }
        isAdding = false
    }
}
