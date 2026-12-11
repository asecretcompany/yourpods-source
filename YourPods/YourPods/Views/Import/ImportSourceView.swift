// YourPods/YourPods/Views/Import/ImportSourceView.swift
import os
import SwiftUI
import UniformTypeIdentifiers

/// The iCloud link of the Apple Podcasts Shortcut. Nil until the Shortcut is published.
enum ImportShortcut {
    static let url: URL? = nil
}

/// "Bring your podcasts": importing a file and pasting links lead, because they work from any app; the
/// apps the listener may be leaving follow as help, and choosing one shows its steps and the actions left for it directly
/// under its row, saying plainly which apps can't export. Onboarding hosts it inline with Not Now; Home, iOS Settings and
/// the Mac's Home present it as a sheet with Done. When a review opens, this screen shows it in place.
struct ImportSourceView: View {
    enum Presentation { case onboarding, sheet }

    let importer: PodcastImporter
    let presentation: Presentation
    var onNotNow: () -> Void = {}
    /// Onboarding only: back to "Where should your podcasts live?". Nil hides Back.
    var onBack: (() -> Void)?
    let onSearch: (String?) -> Void
    let onAdded: () -> Void

    private static let logger = Logger(subsystem: "com.yourpods", category: "import")

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showFilePicker = false
    @State private var pastedText = ""
    /// The app whose help is showing. Nothing is chosen at first.
    @State private var selectedApp: ImportSourceApp?
    /// The help row to scroll into view after a new choice; spent (set back to nil) once the list has scrolled to it.
    @State private var scrollRequest: ImportSourceRow?

    init(importer: PodcastImporter, presentation: Presentation, onNotNow: @escaping () -> Void = {},
         onBack: (() -> Void)? = nil, onSearch: @escaping (String?) -> Void, onAdded: @escaping () -> Void) {
        self.importer = importer
        self.presentation = presentation
        self.onNotNow = onNotNow
        self.onBack = onBack
        self.onSearch = onSearch
        self.onAdded = onAdded
    }

    /// The title heads the list only when onboarding hosts the screen inline; the sheet already shows it as its
    /// navigation title, and a second copy would read twice to VoiceOver.
    static func showsListTitle(for presentation: Presentation) -> Bool { presentation == .onboarding }

    /// OPML by its declared type, XML, text, and any file at all: content decides.
    static let fileTypes: [UTType] = [UTType(importedAs: "org.opml.opml", conformingTo: .xml), .xml, .plainText, .data]

    var body: some View {
        // One container for every branch, with the modifiers below on it. On a `Group` they would pass to whichever
        // branch is live, so each review/sources flip would fire onDisappear and onAppear again (the screen-visible
        // flag) and rebuild the file picker's anchor (Try Another File). `ImportSourceViewHostGuardTests` pins this.
        ZStack {
            if importer.review != nil {
                ImportReviewView(importer: importer, onAdded: onAdded, onCancel: { importer.cancelReview() },
                                 onTryAnotherFile: {
                                     importer.cancelReview()
                                     showFilePicker = true
                                 })
            } else if presentation == .sheet {
                NavigationStack {
                    sources
                        .navigationTitle(ImportStrings.sourceTitle)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                            }
                        }
                }
            } else if let onBack {
                onboardingSources(onBack: onBack)
            } else {
                sources
            }
        }
        .onAppear { importer.isSourceScreenVisible = true }
        .onDisappear {
            // A review shown in place is the importer's open review, and the root presents a sheet for any open review while no
            // source screen is visible. So leaving this screen, by any route, abandons the review first, in the same step:
            // flipping the flag with a review still open would ask the root for a sheet from inside the dismissal that is
            // tearing this one down, and a presentation can't start while another is still dismissing.
            if importer.review != nil { importer.cancelReview() }
            importer.isSourceScreenVisible = false
        }
        // With a review open the only ways out are its own Cancel and Add: a swipe or Esc would drop a selection the
        // listener is still making. Onboarding's own cover is never dismissable, so it stays held there too.
        .interactiveDismissDisabled(presentation == .onboarding || importer.review != nil)
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: Self.fileTypes) { result in
            if case .success(let url) = result {
                Task { await importer.openFile(at: url) }
            }
        }
        // iPad and Mac: drop a file or a block of links anywhere on the screen.
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            for url in files { Task { await importer.openFile(at: url) } }
            return !files.isEmpty
        }
        .dropDestination(for: String.self) { texts, _ in
            importer.openLinks(texts.joined(separator: "\n"), origin: .link)
            return !texts.isEmpty
        }
    }

    /// Onboarding's list with Back where the setup screens before it put theirs: the toolbar on iPhone and iPad, a bar
    /// of its own on the Mac, where a cover shows no toolbar for this stack.
    private func onboardingSources(onBack: @escaping () -> Void) -> some View {
        NavigationStack {
            #if os(macOS)
            sources
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack {
                        Button(action: onBack) {
                            Label { Text(SyncSetupCopy.back) } icon: {
                                Image(systemName: "chevron.left").accessibilityHidden(true)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            #else
            sources
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        AdaptiveToolbarButton(SyncSetupCopy.back, systemImage: "chevron.left", semantic: .action) { onBack() }
                    }
                }
            #endif
        }
    }

    private var sources: some View {
        // The reader scrolls a newly chosen app's help into view (`choose` makes the request); it wraps the list inside `sources`, so
        // the body's modifier chain is untouched.
        ScrollViewReader { proxy in
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        if Self.showsListTitle(for: presentation) {
                            Text(ImportStrings.sourceTitle)
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                        }
                        Text(ImportStrings.sourceSubtitle)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                // Importing a file and pasting links work from any app, so they come first.
                let leading = ImportSourceApp.leadingActions(for: presentation)
                if leading.contains(.file) {
                    Section { actionView(.file) }
                }
                if leading.contains(.paste) {
                    Section(ImportStrings.pasteLinks) { actionView(.paste) }
                }

                // The apps are help: choosing one shows its steps and the actions left for it directly under its row.
                let shortcutAvailable = ImportShortcut.url != nil
                Section(ImportStrings.comingFrom) {
                    ForEach(ImportSourceApp.rows(selected: selectedApp, shortcutAvailable: shortcutAvailable)) { row in
                        switch row {
                        case .app(let app):
                            Button {
                                choose(app)
                            } label: {
                                HStack {
                                    Text(app.name)
                                    Spacer()
                                    if selectedApp == app {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(.tint)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .foregroundStyle(.primary)
                            .accessibilityAddTraits(selectedApp == app ? .isSelected : [])
                            .accessibilityHint(ImportStrings.appHelpHint)
                        case .steps(let app):
                            Text(app.steps(shortcutAvailable: shortcutAvailable))
                                .font(.footnote)
                        case .action(_, let action):
                            actionView(action)
                        }
                    }
                }

                if presentation == .onboarding {
                    Section {
                        Button(ImportStrings.notNow) { onNotNow() }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .task(id: scrollRequest) {
                // Runs after the update that added the help row, so the row exists. No anchor: the list moves only as far as it must
                // to reveal the help's last row, so help that is already on screen doesn't move it, and a help taller than the
                // screen isn't bottom-aligned past its own app row. Animated unless Reduce Motion is on.
                guard let target = scrollRequest else { return }
                proxy.scrollTo(target, anchor: nil, reduceMotion: reduceMotion)
                scrollRequest = nil
            }
        }
    }

    /// Shows the chosen app's help under its row, scrolls it into view and, since VoiceOver can't see the help open there,
    /// announces its steps. Choosing the app that is already chosen changes nothing, scrolls nothing and says nothing.
    private func choose(_ app: ImportSourceApp) {
        guard selectedApp != app else {
            Self.logger.debug("Import source: \(app.name, privacy: .public) is already chosen; nothing to show, scroll to or announce")
            return
        }
        scrollRequest = ImportSourceApp.scrollTargetID(selected: app, previous: selectedApp,
                                                       shortcutAvailable: ImportShortcut.url != nil)
        selectedApp = app
        AccessibilityNotification.Announcement(app.steps(shortcutAvailable: ImportShortcut.url != nil)).post()
    }

    /// One action's control, whether it leads the screen or sits in an app's help.
    @ViewBuilder private func actionView(_ action: ImportSourceAction) -> some View {
        switch action {
        case .file:
            Button {
                showFilePicker = true
            } label: {
                Label(ImportStrings.importFile, systemImage: "doc.badge.plus")
                    .font(.headline)
            }
        case .shortcut:
            if let shortcut = ImportShortcut.url {
                Link(ImportStrings.getShortcut, destination: shortcut)
            }
        case .paste:
            pasteBox
        case .search:
            Button(ImportStrings.searchByName) { onSearch(nil) }
        }
    }

    /// The paste box, under "Paste Links".
    @ViewBuilder private var pasteBox: some View {
        TextField(ImportStrings.pastePlaceholder, text: $pastedText, axis: .vertical)
            .lineLimit(3...8)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
        // Side by side, but stacked at the accessibility sizes: squeezed into one line, "Find Podcasts" wraps between characters.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout())
        layout {
            PasteButton(payloadType: String.self) { strings in
                Task { @MainActor in pastedText = strings.joined(separator: "\n") }
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
            Button(ImportStrings.findPodcasts) {
                importer.openLinks(pastedText, origin: .link)
                pastedText = ""
            }
            .disabled(pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
