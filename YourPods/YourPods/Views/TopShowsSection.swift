import SwiftUI

/// The Apple Podcasts chart used in Add Podcasts and optionally on Home.
struct TopShowsSection: View {
    enum Surface {
        case addPodcasts, home

        var showLimit: Int { self == .home ? 6 : 12 }
    }

    private enum LoadState {
        case loading, loaded(AppleTopShows.Chart), failed
    }

    static let title = LocalizedStringResource("topShows.title", defaultValue: "Top Shows",
                                               comment: "Heading for the highest-ranked shows from Apple Podcasts charts.")

    let surface: Surface
    let onSelect: (PodcastSearchResult) -> Void

    @Environment(SettingsManager.self) private var settings
    @Environment(\.locale) private var locale
    @State private var state: LoadState = .loading
    @State private var retryCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.title)
                        .font(surface == .home ? .title2.bold() : .headline)
                        .accessibilityAddTraits(.isHeader)
                    if case .loaded(let chart) = state {
                        let market = locale.localizedString(forRegionCode: chart.market.uppercased()) ?? chart.market.uppercased()
                        Text(LocalizedStringResource("topShows.source", defaultValue: "Apple Podcasts · \(market)",
                                                     comment: "Apple Podcasts chart attribution. The argument is the localized name of the chart country or region."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                optionsMenu
            }
            .padding(.horizontal)

            switch state {
            case .loading:
                ProgressView("Loading")
                    .padding(.horizontal)
            case .loaded(let chart) where chart.shows.isEmpty:
                Text(LocalizedStringResource("topShows.empty", defaultValue: "No shows available.",
                                             comment: "Message when the Apple chart returned no shows with a public feed."))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            case .loaded(let chart):
                ScrollView(.horizontal) {
                    let shows = Array(chart.shows.prefix(surface.showLimit))
                    Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 12) {
                        ForEach(0..<2) { row in
                            GridRow {
                                let columns = Array(stride(from: row, to: shows.count, by: 2))
                                ForEach(columns, id: \.self) { rank in
                                    let show = shows[rank]
                                    TopShowCard(show: show) { onSelect(show) }
                                        .accessibilitySortPriority(Double(shows.count - rank))
                                }
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .padding(.horizontal)
                }
            case .failed:
                VStack(alignment: .leading, spacing: 6) {
                    Text(LocalizedStringResource("topShows.failed", defaultValue: "Couldn’t load Top Shows.",
                                                 comment: "Message when Apple Top Shows could not be loaded. A Try Again button follows."))
                        .foregroundStyle(.secondary)
                    Button("Try Again") { retryCount += 1 }
                }
                .padding(.horizontal)
            }
        }
        .task(id: retryCount) {
            state = .loading
            do {
                let chart = try await AppleTopShows.shared.load(region: locale.region?.identifier)
                try Task.checkCancellation()
                state = .loaded(chart)
            } catch is CancellationError {
                // The section was hidden or the listener left this screen.
            } catch {
                if !Task.isCancelled { state = .failed }
            }
        }
    }

    private var optionsMenu: some View {
        let title = LocalizedStringResource("topShows.options", defaultValue: "Top Shows Options",
                                            comment: "Accessibility label and Mac tooltip for the Top Shows section menu.")
        return Menu {
            if surface == .home {
                Button(String(localized: "topShows.removeFromHome", defaultValue: "Remove from Home",
                              comment: "Menu action that hides the Top Shows section on the Home screen.")) {
                    settings.showTopShowsOnHome = false
                }
            } else {
                if !settings.showTopShowsOnHome {
                    Button(String(localized: "topShows.addToHome", defaultValue: "Show on Home",
                                  comment: "Menu action that turns on the optional Top Shows section on the Home screen.")) {
                        settings.showTopShowsOnHome = true
                    }
                }
                Button(String(localized: "topShows.hideInSearch", defaultValue: "Hide Top Shows",
                              comment: "Menu action that hides Top Shows in Add Podcasts.")) {
                    settings.showTopShowsInSearch = false
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: title))
        .macTooltip(String(localized: title))
    }
}

/// A Top Shows card: the button that opens the show's preview, and Follow over its artwork. The two are siblings,
/// so VoiceOver reads them as two elements, the card first.
private struct TopShowCard: View {
    let show: PodcastSearchResult
    let open: () -> Void

    var body: some View {
        cardButton
            .accessibilitySortPriority(1)
            .overlay(alignment: .top) {
                FollowButton(feedUrl: show.feedUrl, title: show.title, style: .overlay)
                    .padding(2)
                    // Kept inside the artwork without breaking a word; VoiceOver reads the full words from the button's label and value.
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .frame(width: 132, height: 132, alignment: .bottomTrailing)
            }
            .accessibilityElement(children: .contain)
    }

    private var cardButton: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                CachedAsyncImage(url: show.artworkUrl.flatMap { URL(string: $0) }) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                        .overlay { Image(systemName: "waveform").foregroundStyle(.secondary) }
                }
                .frame(width: 132, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)

                Text(show.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2, reservesSpace: true)
                if let author = show.author {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 132, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
    }
}
