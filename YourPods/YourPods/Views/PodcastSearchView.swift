import SwiftUI
import os

/// Add Podcasts screen with search, add-by-link, protected feed support, and stream previews.
struct PodcastSearchView: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState
    @Environment(PodcastManager.self) private var podcastManager
    /// Optional: a macOS sheet inherits no environment, and Add by Link's review needs the importer only when a link is added.
    @Environment(\.podcastImporter) private var podcastImporter
    
    @State private var searchText = ""
    @State private var results: [PodcastSearchResult] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var selectedResult: PodcastSearchResult?
    /// A link from the field is being opened: a second activation waits for the first.
    @State private var isOpeningLink = false
    /// Under the link row when the link could be read as no podcast; cleared when the field changes.
    @State private var linkError: String?
    /// The shared import sheet ("Import from Another App"), the one Home's Get started card opens.
    @State private var showImport = false
    /// The search field's focus. Dropped before the preview sheet opens, so dismissing the sheet after a Subscribe
    /// doesn't bring the keyboard back over the screen (26.10 field report; the field had no focus handling at all).
    @FocusState private var isSearchFieldFocused: Bool
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // What the field holds, read once per render: words to search for, or links.
                    let fieldInput = SearchFieldInput.classify(searchText)

                    // Connectivity banner
                    OfflineBanner()
                    
                    // Prominent Search Box
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Search", systemImage: "magnifyingglass")
                            .font(.headline)
                            .padding(.horizontal)
                        
                        SearchBar(text: $searchText, isSearching: $isSearching, isFocused: $isSearchFieldFocused)
                            .onChange(of: searchText) { _, newValue in
                                debounceSearch(newValue)
                            }
                            .onChange(of: navigationState.searchQueryToApply, initial: true) { _, query in
                                guard let query else { return }
                                navigationState.searchQueryToApply = nil
                                searchText = query      // the onChange above runs the search
                            }
                    }
                    
                    if searchText.isEmpty {
                        if settings.showTopShowsInSearch, navigationState.searchQueryToApply == nil {
                            TopShowsSection(surface: .addPodcasts) { result in
                                isSearchFieldFocused = false
                                selectedResult = result
                            }
                        }
                    } else if case .links(let candidates) = fieldInput {
                        // A link is never searched: one row adds it, through the same route as Add by Link.
                        LinkAddRow(count: candidates.count, address: fieldInput.linkAddress,
                                   opensReview: LinkAddRoute.route(for: candidates) == .review, isOpening: isOpeningLink) {
                            openLink()
                        }
                        if let linkError {
                            Label(linkError, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                                .font(.callout)
                                .padding(.horizontal)
                        }
                    } else if fieldInput == .linkInProgress {
                        // A link still being typed shows nothing and searches nothing.
                        EmptyView()
                    } else if isSearching {
                        HStack {
                            Spacer()
                            ProgressView("Searching...")
                            Spacer()
                        }
                        .padding(.top, 30)
                    } else if let error = errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .padding()
                    } else if !results.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(results) { result in
                                SearchResultRow(result: result) {
                                    isSearchFieldFocused = false
                                    selectedResult = result
                                }
                                Divider()
                                    .padding(.leading, 76)
                            }
                        }
                        .yourPodsGlass(role: .card, cornerRadius: 12)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal)
                    } else if searchText.count >= 2 {
                        ContentUnavailableView("No Results", systemImage: "magnifyingglass",
                                               description: Text("Try a different search term."))
                        .padding(.top, 30)
                    }
                    
                    // Import from another app: the same screen Home's Get started card opens. Hidden when this window has no
                    // importer (a macOS sheet inherits no environment), where the sheet would be empty.
                    if podcastImporter != nil {
                        Button {
                            showImport = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.title2)
                                    .foregroundStyle(.blue)
                                    .frame(width: 56)
                                    .accessibilityHidden(true)
                                Text(ImportStrings.importFromAnotherApp)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(ImportStrings.opensImportScreen)
                        .yourPodsGlass(role: .card, cornerRadius: 12)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal)
                    }

                    // Add by Link
                    AddByLinkCard()
                    
                    // Protected Feed
                    ProtectedFeedCard()
                }
                .padding(.vertical)
            }
            .scrollDismissesKeyboard(.interactively)
            .miniPlayerScrollInset()
            .navigationTitle("Add Podcasts")
            .podcastPreview(selection: $selectedResult)
            .importSourceSheet(isPresented: $showImport)
        }
    }
    
    /// Searches only what `SearchFieldInput` calls words. A link, or anything shaped like one still being typed, cancels the
    /// pending search and sends nothing: a private feed's `user:password@` never reaches the search provider.
    private func debounceSearch(_ text: String) {
        searchTask?.cancel()
        linkError = nil
        guard let query = SearchFieldInput.classify(text).providerQuery else {
            Self.linkLog.debug("⟦GETSTARTED⟧ Search: the field holds no words to search; nothing sent")
            results = []
            errorMessage = nil
            isSearching = false
            return
        }
        guard query.count >= 2 else { results = []; isSearching = false; return }
        
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            // Read the field again when the timer fires: only the words it holds now are searched, never a link.
            guard SearchFieldInput.classify(searchText).providerQuery == query else {
                Self.linkLog.debug("⟦GETSTARTED⟧ Search: the field changed before the search ran; nothing sent")
                return
            }
            await performSearch(query)
        }
    }

    private static let linkLog = Logger(subsystem: "com.yourpods", category: "getStarted")

    /// Opens what the field's link row offers: the preview for one plain feed, the import review for anything else.
    /// The field keeps its text whatever happens, as it does when a search result is opened; a link that reads as no
    /// podcast says so under the row.
    private func openLink() {
        guard !isOpeningLink else {
            Self.linkLog.debug("⟦GETSTARTED⟧ Search: a link is already opening; the second request is ignored")
            return
        }
        isOpeningLink = true
        isSearchFieldFocused = false
        linkError = nil
        let text = searchText
        let adder = LinkAdder.live(podcastManager: podcastManager, navigationState: navigationState, importer: podcastImporter)
        Task { @MainActor in
            let result = await adder.add(text)
            if let message = result.message(fieldNow: searchText, added: text) {
                linkError = message
                AccessibilityNotification.Announcement(message).post()
            }
            isOpeningLink = false
        }
    }
    
    @MainActor
    private func performSearch(_ query: String) async {
        isSearching = true
        errorMessage = nil
        
        let result = SearchProviderResolver.resolve(
            provider: settings.searchProvider,
            apiKey: settings.podcastIndexApiKey,
            apiSecret: settings.podcastIndexApiSecret
        )
        
        let provider: PodcastSearchProvider
        switch result {
        case .provider(let p):
            provider = p
        case .missingCredentials(let message):
            errorMessage = message
            isSearching = false
            return
        }
        
        let outcome: Result<[PodcastSearchResult], Error>
        do {
            outcome = .success(try await provider.search(query))
        } catch {
            outcome = .failure(error)
        }
        // A search the field has moved on from (more words, or a link) writes nothing over what the field shows now.
        guard !Task.isCancelled, SearchFieldInput.classify(searchText).providerQuery == query else {
            Self.linkLog.debug("⟦GETSTARTED⟧ Search: a finished search no longer matches the field; its results are dropped")
            return
        }
        switch outcome {
        case .success(let found):
            results = found
        case .failure(let error):
            errorMessage = error.localizedDescription
            results = []
        }
        isSearching = false
    }
}

// MARK: - Prominent Search Bar

private struct SearchBar: View {
    @Binding var text: String
    @Binding var isSearching: Bool
    var isFocused: FocusState<Bool>.Binding
    
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.blue)
                .font(.title3)
            
            TextField("Enter a podcast name", text: $text)
                .font(.body)
                .focused(isFocused)
                .submitLabel(.search)
                .onSubmit { isFocused.wrappedValue = false }
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel("Clear Search")
                .macTooltip("Clear Search")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .inputFieldSurface(cornerRadius: 14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.blue.opacity(0.3), lineWidth: 1.5)
        )
        .padding(.horizontal)
    }
}

// MARK: - Search Result Row

/// A search result: the button that opens its preview, and beside it (never inside it) Follow, which lays the two
/// out (`FollowRowLayout`).
private struct SearchResultRow: View {
    let result: PodcastSearchResult
    let onTap: () -> Void
    
    var body: some View {
        FollowButton(feedUrl: result.feedUrl, title: result.title) {
            Button(action: onTap) {
                SearchResultRowContent(result: result)
            }
            .buttonStyle(.plain)
        }
    }
}

/// The measures a search result row is drawn with, shared by the row (`SearchResultRowContent`), the line `FollowRowLayout`
/// writes under its title, and the test that measures the row.
enum SearchRowMetrics {
    /// The row's side inset.
    static let inset: CGFloat = 16
    /// The artwork's side.
    static let artwork: CGFloat = 56
    /// The gap between the artwork, the words and the chevron.
    static let spacing: CGFloat = 12
    /// Where the title starts: the inset, the artwork and the gap after it.
    static var textLeading: CGFloat { inset + artwork + spacing }
}

/// What a search result's preview button draws: artwork, title, author and the rest, and a chevron. Internal so
/// `FollowButtonLabelTests` lays out the real row.
struct SearchResultRowContent: View {
    let result: PodcastSearchResult
    /// Told the title's laid-out width. Only the row measurement test passes one.
    var titleWidth: ((CGFloat) -> Void)?

    var body: some View {
        HStack(spacing: SearchRowMetrics.spacing) {
            CachedAsyncImage(url: URL(string: result.artworkUrl ?? "")) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .overlay { Image(systemName: "waveform").foregroundStyle(.secondary) }
            }
            .frame(width: SearchRowMetrics.artwork, height: SearchRowMetrics.artwork)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title)
                    .font(.subheadline.bold())
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .background {
                        if let titleWidth {
                            GeometryReader { proxy in
                                Color.clear
                                    .onAppear { titleWidth(proxy.size.width) }
                                    .onChange(of: proxy.size.width) { _, width in titleWidth(width) }
                            }
                        }
                    }
                if let author = result.author {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let genre = result.genre {
                    Text(genre)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let description = result.description, !description.isEmpty {
                    Text(description.strippingHTML())
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let website = result.websiteUrl, let url = URL(string: website), let host = url.host() {
                    Label(host, systemImage: "globe")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                }
            }
            
            Spacer()
            
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, SearchRowMetrics.inset)
        .padding(.vertical, 8)
    }
}

// MARK: - Add by Link Card

private struct AddByLinkCard: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.podcastImporter) private var podcastImporter
    @State private var feedUrl = ""
    @State private var isAdding = false
    /// Under the field when nothing at the text could be read as a podcast; cleared when the field changes.
    @State private var error: String?
    
    private var isInsecure: Bool {
        URLSanitizer.isInsecure(feedUrl)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Add by Link", systemImage: "link")
                .font(.headline)
            
            HStack {
                TextField("RSS feed URL", text: $feedUrl)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .onSubmit {
                        if !feedUrl.isEmpty && !isAdding { addByLink() }
                    }
                    .onChange(of: feedUrl) { error = nil }
                
                Button {
                    addByLink()
                } label: {
                    if isAdding {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
                .disabled(feedUrl.isEmpty || isAdding)
                .accessibilityLabel("Add Podcast")
                .macTooltip("Add Podcast")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .inputFieldSurface(cornerRadius: 10)
            
            if isInsecure {
                Label {
                    Text("This feed uses HTTP. Data will be sent unencrypted. Use HTTPS if available.")
                        .font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                }
            }
            
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.caption)
            }
        }
        .padding(.horizontal)
    }
    
    /// Reads the field with the search field's reader and takes the same route: the preview for one plain feed, the
    /// import review for anything else. Nothing is subscribed from here directly. The field empties only when a preview, the
    /// library page or the review is shown; text no podcast could be read from stays, with a message under it.
    private func addByLink() {
        guard !isAdding else {
            Self.logger.debug("⟦GETSTARTED⟧ Add by Link: a link is already being added; the second request is ignored")
            return
        }
        isAdding = true
        error = nil
        let text = feedUrl
        let adder = LinkAdder.live(podcastManager: podcastManager, navigationState: navigationState, importer: podcastImporter)
        Task { @MainActor in
            let result = await adder.add(text)
            if result.clearsField(fieldNow: feedUrl, added: text) { feedUrl = "" }
            if let message = result.message(fieldNow: feedUrl, added: text) {
                error = message
                AccessibilityNotification.Announcement(message).post()
            }
            isAdding = false
        }
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")
}

// MARK: - Adding a link

extension LinkAdder {
    /// The adder this screen uses: the feed read through `DeepLinkRouter.live`, a preview or library page presented with
    /// `applyClosingModal` (Add Podcasts can be drawn in the hidden-destination sheet, and the root presents one sheet at a time),
    /// and the import review by `LinkAdder.openReview` (held by the import until there is a profile; else opened once that sheet has
    /// gone). With no importer nothing opens.
    @MainActor
    fileprivate static func live(podcastManager: PodcastManager, navigationState: NavigationState,
                                 importer: PodcastImporter?) -> LinkAdder {
        LinkAdder(
            resolvePodcast: { feed in
                let router = DeepLinkRouter.live(podcastManager: podcastManager)
                return await router.resolve(.podcast(feed: feed))
            },
            present: { navigationState.applyClosingModal($0) },
            openReview: { text in LinkAdder.openReview(text, importer: importer, navigation: navigationState) })
    }
}

// MARK: - Link Row

/// The search field's row for a link: "Add This Link" with the reader's address, which never carries a password,
/// or "Add 3 Links" for several. Its hint says whether a preview or the import review opens.
private struct LinkAddRow: View {
    let count: Int
    let address: String?
    let opensReview: Bool
    let isOpening: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "link.badge.plus")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .frame(width: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(SearchLinkCopy.addTitle(count: count))
                        .font(.subheadline.bold())
                        .foregroundStyle(.primary)
                    if let address {
                        Text(verbatim: address)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
                if isOpening {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOpening)
        .accessibilityHint(SearchLinkCopy.hint(opensReview: opensReview))
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }
}

// MARK: - Protected Feed Card

private struct ProtectedFeedCard: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings: SettingsManager?
    @State private var feedUrl = ""
    @State private var username = ""
    @State private var password = ""
    @State private var requiresAuth = true
    @State private var isAdding = false
    @State private var error: String?
    @State private var success = false
    
    private var isInsecure: Bool {
        URLSanitizer.isInsecure(feedUrl)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Protected Feed", systemImage: "lock.shield")
                .font(.headline)
            
            TextField("Protected feed URL", text: $feedUrl)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .inputFieldSurface(cornerRadius: 10)
            
            if isInsecure {
                Label {
                    Text("Credentials will be sent unencrypted over HTTP. Use HTTPS for security.")
                        .font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                }
            }
            
            Toggle("Authentication Required", isOn: $requiresAuth)
                .font(.subheadline)
            
            if requiresAuth {
                TextField("Username", text: $username)
                    #if os(iOS)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .inputFieldSurface(cornerRadius: 10)
                
                RevealableSecureField(label: "Password", text: $password)
                    .textContentType(.password)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .inputFieldSurface(cornerRadius: 10)
                
                #if os(iOS)
                // The Watch copies this login to download episodes while Sync to Apple Watch is on.
                if settings?.watchSyncEnabled == true {
                    Text(String(localized: "podcastSettings.credentials.watchFooter", defaultValue: "Your Apple Watch also uses this login to download episodes.",
                                comment: "Footer under a protected podcast's login fields, shown while Sync to Apple Watch is on."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                #endif
            }
            
            Button {
                addProtectedFeed()
            } label: {
                if isAdding {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("Add Protected Feed")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(feedUrl.isEmpty || (requiresAuth && (username.isEmpty || password.isEmpty)) || isAdding)
            
            if let error {
                Text(error).foregroundStyle(.red).font(.caption)
            }
            if success {
                VStack(spacing: 4) {
                    Label("Podcast added!", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.caption)
                    if requiresAuth {
                        Label("Credentials stored securely on this device only — not synced to any server.", systemImage: "lock.shield.fill")
                            .foregroundStyle(.secondary).font(.caption2)
                    }
                }
            }
        }
        .padding(.horizontal)
    }
    
    private func addProtectedFeed() {
        isAdding = true
        error = nil
        success = false
        Task {
            do {
                // Pass auth credentials to the subscription method
                try await podcastManager.addSubscription(
                    url: feedUrl,
                    username: requiresAuth ? username : nil,
                    password: requiresAuth ? password : nil
                )
                feedUrl = ""
                username = ""
                password = ""
                success = true
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    success = false
                }
            } catch is CancellationError {
                // A cancelled subscribe stored nothing and is not an error to show.
            } catch {
                self.error = error.localizedDescription
            }
            isAdding = false
        }
    }
}

// MARK: - Podcast Preview Sheet

extension View {
    @MainActor
    func podcastPreview(selection: Binding<PodcastSearchResult?>) -> some View {
        modifier(PodcastPreviewPresentation(selection: selection))
    }
}

private struct PodcastPreviewPresentation: ViewModifier {
    @Binding var selection: PodcastSearchResult?
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settings
    @Environment(\.savedListLibrary) private var savedListLibrary

    func body(content: Content) -> some View {
        content.sheet(item: $selection) { result in
            // Mac sheets can be separate windows. Supply the managers and the library the preview uses for Add to Playlist.
            PodcastPreviewSheet(result: result, savedListLibrary: savedListLibrary)
                .environment(podcastManager)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(settings)
        }
    }
}

private struct PodcastPreviewSheet: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss
    let result: PodcastSearchResult
    /// The playlist library the search screen read, or nil where its window holds none (then no row offers Add to Playlist).
    let savedListLibrary: SavedListLibrary?

    @State private var savedListSheetItem: SavedListSheetItem?
    @State private var previewEpisodes: [PreviewEpisode] = []
    @State private var isLoadingEpisodes = true
    @State private var isSubscribing = false
    @State private var subscribeError: String?
    @State private var subscribed = false
    @State private var feedDescription: String?
    @State private var feedWebsite: String?
    
    /// Tracks episode IDs that have been added to the queue, for visual feedback.
    @State private var queuedEpisodeIds: Set<UUID> = []
    /// Tracks episode IDs already in the queue (checked on load).
    @State private var alreadyInQueueIds: Set<UUID> = []
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Podcast Header
                    HStack(spacing: 16) {
                        CachedAsyncImage(url: URL(string: result.artworkUrl ?? "")) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                                .overlay {
                                    Image(systemName: "waveform")
                                        .font(.title)
                                        .foregroundStyle(.secondary)
                                }
                        }
                        .frame(width: 120, height: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        
                        VStack(alignment: .leading, spacing: 6) {
                            Text(result.title)
                                .font(.title3.bold())
                                .lineLimit(3)
                            if let author = result.author {
                                Text(author)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if let genre = result.genre {
                                Text(genre)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .padding(.horizontal)
                    
                    // Action Buttons
                    HStack(spacing: 12) {
                        Button {
                            subscribe()
                        } label: {
                            HStack {
                                if isSubscribing {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                }
                                Text(subscribed
                                     ? String(localized: "search.subscribed",
                                              defaultValue: "Subscribed ✓",
                                              comment: "Button state after the user follows a podcast. Keep the ✓ glyph. This is FOLLOWING A SHOW, not a paid subscription.")
                                     : String(localized: "search.subscribe",
                                              defaultValue: "Subscribe",
                                              comment: "Button that adds this podcast to the user's library. This is FOLLOWING A SHOW — no money is involved. The paid-plan button is a separate string."))
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(subscribed ? .green : .accentColor)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .disabled(isSubscribing || subscribed)
                    }
                    .padding(.horizontal)
                    
                    if let error = subscribeError {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.caption)
                            .padding(.horizontal)
                    }
                    
                    // Description (prefer search result, fall back to feed)
                    let descriptionText = (result.description?.isEmpty == false ? result.description : nil) ?? feedDescription
                    if let description = descriptionText, !description.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("About")
                                .font(.headline)
                            Text(description.strippingHTML())
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal)
                    }
                    
                    // Website (prefer search result, fall back to feed)
                    let websiteText = result.websiteUrl ?? feedWebsite
                    if let website = websiteText, let url = URL(string: website), let host = url.host() {
                        Link(destination: url) {
                            Label(host, systemImage: "globe")
                                .font(.subheadline)
                        }
                        .padding(.horizontal)
                    }
                    
                    // Latest Episodes with Stream + Queue Buttons
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Latest Episodes")
                            .font(.headline)
                            .padding(.horizontal)
                        
                        if isLoadingEpisodes {
                            HStack {
                                Spacer()
                                ProgressView("Loading episodes...")
                                Spacer()
                            }
                            .padding()
                        } else if previewEpisodes.isEmpty {
                            Text("No episodes available")
                                .foregroundStyle(.secondary)
                                .padding(.horizontal)
                        } else {
                            ForEach(previewEpisodes) { episode in
                                previewEpisodeRow(episode)
                                
                                if episode.id != previewEpisodes.last?.id {
                                    Divider()
                                        .padding(.horizontal)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical)
            }
            .navigationTitle("Preview")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
            .task {
                await loadPreviewEpisodes()
            }
        }
        // A sheet is its own presentation root: a question raised behind it never appears.
        .downloadNetworkPrompt()
        .sheet(item: $savedListSheetItem) { item in
            AddToSavedListSheet(draft: item.draft)
                .environment(\.savedListLibrary, savedListLibrary)
        }
    }
    
    // MARK: - Episode Row
    
    @ViewBuilder
    private func previewEpisodeRow(_ episode: PreviewEpisode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title)
                        .font(.subheadline.bold())
                        .lineLimit(2)
                    if let pubDate = episode.pubDate {
                        Text(pubDate, style: .date)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                
                Spacer()
                
                if let audioUrl = episode.audioUrl {
                    HStack(spacing: 8) {
                        // Add-to-queue button (with visual feedback). Same
                        // addToQueue(playNext: false) call as the context menu
                        // below, so it says the same thing the menu says.
                        if queuedEpisodeIds.contains(episode.id) {
                            // Just added — show confirmation
                            Label("Added", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .motionTransition(.scale.combined(with: .opacity))
                        } else if alreadyInQueueIds.contains(episode.id) {
                            // Already in queue from previous add
                            Text("In Queue")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            // Add to queue button
                            Button {
                                addToQueue(episode, audioUrl: audioUrl, playNext: false)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundColor(.orange)
                            }
                            .accessibilityLabel("Add to Queue")
                            .macTooltip("Add to Queue")
                        }
                        
                        PreviewDownloadButton(guid: episode.guid) { requestDownload in
                            download(episode, audioUrl: audioUrl, using: requestDownload)
                        }
                        
                        // Stream button (play without subscribing)
                        Button {
                            streamEpisode(episode, audioUrl: audioUrl)
                        } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.title2)
                                .foregroundColor(.accentColor)
                        }
                        .accessibilityLabel("Stream episode")
                        .macTooltip("Stream episode")
                    }
                }
            }
            
            if let description = episode.description {
                Text(description.strippingHTML())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .adaptiveEpisodeDragSource {
            guard let audioUrl = episode.audioUrl else { return nil }
            return .preview(episode.makeQueueItem(audioUrl: audioUrl, podcast: result))
        }
        .contextMenu {
            if let audioUrl = episode.audioUrl {
                Button {
                    addToQueue(episode, audioUrl: audioUrl, playNext: true)
                } label: {
                    Label("Play Next", systemImage: "text.insert")
                }
                
                Button {
                    addToQueue(episode, audioUrl: audioUrl, playNext: false)
                } label: {
                    Label("Add to Queue", systemImage: "text.append")
                }

                if savedListLibrary != nil {
                    Button {
                        addToPlaylist(episode, audioUrl: audioUrl)
                    } label: {
                        Label("Add to Playlist…", systemImage: "text.badge.plus")
                    }
                }

                PreviewDownloadMenuItem { requestDownload in
                    download(episode, audioUrl: audioUrl, using: requestDownload)
                }
                
                Divider()
                
                Button {
                    streamEpisode(episode, audioUrl: audioUrl)
                } label: {
                    Label("Stream Now", systemImage: "play.fill")
                }
                
                Button {
                    podcastManager.toggleHidden(guid: episode.guid, podcastUrl: result.feedUrl, audioUrl: audioUrl)
                } label: {
                    let isHidden = podcastManager.episodeActionSync.isHidden(guid: episode.guid)
                    Label(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash")
                }
            }
        }
        // An all-literal ternary binds LocalizedStringKey and extracts both
        // words. The `{ … }()` closure this replaces returned String, so
        // neither "Unhide" nor "Hide" ever reached the catalog.
        .accessibilityAction(named: podcastManager.episodeActionSync.isHidden(guid: episode.guid) ? "Unhide" : "Hide") {
            if let audioUrl = episode.audioUrl {
                podcastManager.toggleHidden(guid: episode.guid, podcastUrl: result.feedUrl, audioUrl: audioUrl)
            }
        }
    }
    
    // MARK: - Actions
    
    private func subscribe() {
        isSubscribing = true
        subscribeError = nil
        Task {
            do {
                try await podcastManager.addSubscription(url: result.feedUrl)
                subscribed = true
            } catch is CancellationError {
                // A cancelled subscribe stored nothing and is not an error to show.
            } catch {
                subscribeError = "Failed to subscribe: \(error.localizedDescription)"
            }
            isSubscribing = false
        }
    }
    
    private func streamEpisode(_ episode: PreviewEpisode, audioUrl: String) {
        let tempItem = playerManager.preparedExternalItem(episode.makeQueueItem(audioUrl: audioUrl, podcast: result))
        playerManager.playExplicitQueueItem(tempItem)
    }
    
    /// Opens Add to Playlist for the episode. Prepared like every other item this sheet builds (`SearchPreviewQueueItemTests`); the
    /// playlist keeps only the row's identity and titles, which preparing leaves as they are.
    private func addToPlaylist(_ episode: PreviewEpisode, audioUrl: String) {
        let item = playerManager.preparedExternalItem(episode.makeQueueItem(audioUrl: audioUrl, podcast: result))
        savedListSheetItem = SavedListSheetItem(queueItem: item, library: savedListLibrary)
    }

    private func addToQueue(_ episode: PreviewEpisode, audioUrl: String, playNext: Bool) {
        let item = playerManager.preparedExternalItem(episode.makeQueueItem(audioUrl: audioUrl, podcast: result))
        // The relisten (gPodder's marker, Pro's /queue/add) and Play Next's move of a queued twin happen in there.
        guard playerManager.enqueueExternalItem(item, playNext: playNext) else { return }
        
        // Visual feedback — show "Added" for 2 seconds
        withAnimation(.easeInOut(duration: 0.3)) {
            _ = queuedEpisodeIds.insert(episode.id)
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.3)) {
                _ = queuedEpisodeIds.remove(episode.id)
                _ = alreadyInQueueIds.insert(episode.id)
            }
        }
    }
    
    /// Adds the episode to Up Next once, then asks for its download. The caller hands over the
    /// `requestDownload` it read below this sheet's own `.downloadNetworkPrompt()`.
    private func download(_ episode: PreviewEpisode, audioUrl: String, using requestDownload: DownloadRequestAction) {
        let item = playerManager.preparedExternalItem(episode.makeQueueItem(audioUrl: audioUrl, podcast: result))
        Task { @MainActor in
            do {
                if try await QueueAndDownload.perform(item, privacyMode: settings.p3Enabled, player: playerManager,
                                                      podcastManager: podcastManager, downloadManager: downloadManager,
                                                      requestDownload: requestDownload) {
                    _ = alreadyInQueueIds.insert(episode.id)
                }
            } catch {
                Logger(subsystem: "com.yourpods", category: "Queue").error("Queue/download failed: \(String(describing: error), privacy: .public)")
            }
        }
    }
    
    @MainActor
    private func loadPreviewEpisodes() async {
        isLoadingEpisodes = true
        defer { isLoadingEpisodes = false }
        do {
            let rssService = RSSService()

            // A preview holds no episodes of its own — `previewEpisodes` starts empty —
            // so it needs the body, not a revalidation. Validators outlive the process
            // now, so previewing a podcast the library already refreshed (or previewing
            // the same one twice inside 30 days) would otherwise send `If-None-Match`,
            // take the 304 branch, and get `nil` back.
            await rssService.invalidateValidators(for: [result.feedUrl])

            guard let (podcast, episodes) = try await rssService.fetchFeed(url: result.feedUrl) else { return }
            feedDescription = podcast.description
            feedWebsite = podcast.website
            let sorted = episodes.sorted { ($0.pubDate ?? .distantPast) > ($1.pubDate ?? .distantPast) }
            previewEpisodes = sorted.prefix(20).map { ep in
                PreviewEpisode(
                    guid: ep.guid,
                    title: ep.title,
                    pubDate: ep.pubDate,
                    description: ep.description,
                    audioUrl: ep.audioUrl,
                    imageUrl: ep.imageUrl,
                    durationSeconds: ep.durationSeconds,
                    chaptersUrl: ep.chaptersUrl,
                    transcriptUrl: ep.transcriptUrl
                )
            }
        } catch {
            // Silently fail — just show empty episodes
        }
    }
}

/// Lightweight model for preview episodes (not persisted).
///
/// `id` is a per-parse identity for SwiftUI's `ForEach` only. It is NOT the episode's
/// identity anywhere else in the app — that is `guid`, which is what `makeQueueItem`
/// must carry into `QueueItem.id`.
struct PreviewEpisode: Identifiable {
    let id = UUID()
    let guid: String
    let title: String
    let pubDate: Date?
    let description: String?
    let audioUrl: String?
    /// Episode-specific artwork (e.g., The Daily uses unique photos per episode).
    /// Falls back to podcast artwork in makeQueueItem if nil.
    let imageUrl: String?
    /// Duration in seconds from itunes:duration in the RSS feed.
    let durationSeconds: Int?
    /// Podcasting 2.0 chapters URL
    let chaptersUrl: String?
    /// Podcasting 2.0 transcript URL
    let transcriptUrl: String?

    /// Creates a QueueItem from preview episode data — no subscription required.
    /// Carries all available RSS metadata so the detail sheet can display full episode info
    /// even when the podcast is not in the user's library.
    ///
    /// `QueueItem.id` is the episode GUID, not this struct's `id`. Everything downstream
    /// keys off it: downloaded-file lookup, played state, queue de-duplication, and the
    /// `episodeGuid` sent to Pro. A per-parse `UUID` satisfies the type and misses every
    /// one of them — and gives the same episode a new identity each time it is listed.
    func makeQueueItem(audioUrl: String, podcast: PodcastSearchResult) -> QueueItem {
        QueueItem(
            id: guid,
            title: title,
            podcastTitle: podcast.title,
            audioUrl: audioUrl,
            artworkUrl: imageUrl ?? podcast.artworkUrl,
            durationSeconds: durationSeconds,
            positionSeconds: 0,
            podcastUrl: podcast.feedUrl,
            pubDate: pubDate,
            podcastAuthor: podcast.author,
            chaptersUrl: chaptersUrl,
            transcriptUrl: transcriptUrl,
            episodeDescription: description
        )
    }
}

/// The Download button on a search-preview episode row. Its own view for two reasons. Download progress
/// redraws only this button, not the whole sheet. And it reads `requestDownload` below the sheet's own
/// `.downloadNetworkPrompt()` (an `@Environment` read sees what is above the view that declares it), so
/// the cellular question opens in front of this sheet.
private struct PreviewDownloadButton: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    let guid: String
    let perform: (DownloadRequestAction) -> Void

    var body: some View {
        let isDownloaded = downloadManager.isDownloaded(guid)
        let isBusy = EpisodeDownloadHelper.isDownloadInProgress(downloadManager.activeDownloads[guid])
        // One control to VoiceOver in every state, named "Download Episode" with its state as the value, as the
        // shared-episode sheet's button is. What a sighted user sees still changes: a button, a spinner, a checkmark.
        Group {
            if isDownloaded {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Download Episode")
            } else if isBusy {
                ProgressView()
                    .accessibilityLabel("Download Episode")
            } else {
                Button { perform(requestDownload) } label: {
                    Image(systemName: "arrow.down.circle.fill").font(.title3)
                }
                .accessibilityLabel("Download Episode")
                .macTooltip("Download Episode")
            }
        }
        .accessibilityValue(isDownloaded ? "Downloaded" : (isBusy ? "Downloading" : ""))
        .accessibilityHint("Adds the episode to the queue and downloads it.")
    }
}

/// The same read, for the row's context menu.
private struct PreviewDownloadMenuItem: View {
    @Environment(\.requestDownload) private var requestDownload
    let perform: (DownloadRequestAction) -> Void

    var body: some View {
        Button { perform(requestDownload) } label: { Label("Download", systemImage: "arrow.down.circle") }
    }
}

// MARK: - Field surface

private extension View {
    /// The surface behind a text field. iOS keeps its glass card. On the Mac a glass card under the field's own bezel
    /// drew two boxes, a dark halo in dark mode and next to no edge in light mode, so the Mac draws
    /// one solid field with a visible border and a borderless field inside it.
    @ViewBuilder
    func inputFieldSurface(cornerRadius: CGFloat) -> some View {
        #if os(macOS)
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        self
            .textFieldStyle(.plain)
            .background(Color(nsColor: .textBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1))
        #else
        self
            .yourPodsGlass(role: .card, cornerRadius: cornerRadius)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        #endif
    }
}
