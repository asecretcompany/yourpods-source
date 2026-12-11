import SwiftUI

/// The `<podcast:person>` credits of a show or an episode: who hosts it and who is on it.
///
/// `.podcast` is a heading over a horizontal row of chips (the show's page). `.episode` is the same chips,
/// smaller and wrapped and centred, with no visible heading (the episode page; the web shows none). Draws
/// nothing when the feed credits no one.
///
/// Names and roles are feed data: shown with `Text(verbatim:)`, never translated.
struct FeedPersonsView: View {
    enum Style { case podcast, episode }

    private let json: String?
    private let style: Style

    /// Decoded in `.onChange(of: json, initial: true)`, never here or in `body`: `init` runs with every parent
    /// body, and `EpisodeDetailSheet`'s body re-evaluates on every playback tick while its episode plays.
    @State private var persons: [FeedPerson] = []

    init(json: String?, style: Style) {
        self.json = json
        self.style = style
    }

    var body: some View {
        Group {
            if let display = FeedPersonsDisplay.make(persons) {
                content(display)
            }
        }
        .onChange(of: json, initial: true) {
            persons = FeedPerson.decode(json)
        }
    }

    private func content(_ display: (heading: FeedPersonsDisplay.Heading, shown: [FeedPerson])) -> some View {
        let chips = ForEach(Array(display.shown.enumerated()), id: \.offset) { _, person in
            FeedPersonChip(person: person, style: style)
        }
        return Group {
            switch style {
            case .podcast:
                VStack(alignment: .leading, spacing: 6) {
                    heading(display.heading)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) { chips }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .episode:
                FeedPersonsWrappingLayout(spacing: 6) { chips }
                    .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(display.heading == .hostedBy ? "podcast.persons.hostedBy" : "podcast.persons.hostsAndGuests")
    }

    private func heading(_ heading: FeedPersonsDisplay.Heading) -> Text {
        heading == .hostedBy ? Text("podcast.persons.hostedBy") : Text("podcast.persons.hostsAndGuests")
    }
}

/// One credited person: a round picture, the name, and the role in parentheses unless they host.
private struct FeedPersonChip: View {
    let person: FeedPerson
    let style: FeedPersonsView.Style

    @ScaledMetric(relativeTo: .subheadline) private var podcastAvatarSize: CGFloat = 28
    @ScaledMetric(relativeTo: .caption) private var episodeAvatarSize: CGFloat = 22

    private var avatarSize: CGFloat { style == .podcast ? podcastAvatarSize : episodeAvatarSize }

    var body: some View {
        let label = HStack(spacing: 6) {
            avatar
            Text(verbatim: person.name)
                .font(style == .podcast ? .subheadline : .caption)
                .foregroundStyle(.primary)
            if let role = FeedPersonsDisplay.roleLabel(person) {
                Text(verbatim: "(\(role))")
                    .font(style == .podcast ? .caption : .caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 3)
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.12))
        // Not a Capsule: at accessibility sizes a name wraps to several lines, and a capsule's round ends would cut it.
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

        if let link = FeedPersonsDisplay.safeLink(person.href) {
            Link(destination: link) { label }
                .buttonStyle(.plain)
                .accessibilityLabel(FeedPersonsDisplay.accessibilityLabel(person))
                .accessibilityHint("a11y.person.link.hint")
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(FeedPersonsDisplay.accessibilityLabel(person))
        }
    }

    private var avatar: some View {
        CachedAsyncImage(url: FeedPersonsDisplay.imageURL(person.img)) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .foregroundStyle(.secondary)
        }
        .frame(width: avatarSize, height: avatarSize)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// Lays chips out left to right and starts a new line when one does not fit, each line centred.
private struct FeedPersonsWrappingLayout: Layout {
    var spacing: CGFloat

    /// A chip's size, never wider than the line, so a long name wraps inside its chip instead of overflowing.
    private func size(of subview: LayoutSubview, width: CGFloat) -> CGSize {
        subview.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
    }

    private func lines(for subviews: Subviews, width: CGFloat) -> [[Int]] {
        var lines: [[Int]] = [[]]
        var x: CGFloat = 0
        for index in subviews.indices {
            let size = size(of: subviews[index], width: width)
            if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append(index)
            x += size.width + spacing
        }
        return lines
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var height: CGFloat = 0
        var widest: CGFloat = 0
        for line in lines(for: subviews, width: width) {
            let sizes = line.map { size(of: subviews[$0], width: width) }
            height += (sizes.map(\.height).max() ?? 0) + (height > 0 ? spacing : 0)
            widest = max(widest, sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(sizes.count - 1, 0)))
        }
        // An infinite proposal (a horizontal ScrollView, say) has no width to fill: report what the chips need.
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: proposedWidth ?? widest, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(for: subviews, width: bounds.width) {
            let sizes = line.map { size(of: subviews[$0], width: bounds.width) }
            let lineWidth = sizes.map(\.width).reduce(0, +) + spacing * CGFloat(max(sizes.count - 1, 0))
            var x = bounds.minX + max((bounds.width - lineWidth) / 2, 0)
            let lineHeight = sizes.map(\.height).max() ?? 0
            for (offset, index) in line.enumerated() {
                subviews[index].place(at: CGPoint(x: x, y: y + (lineHeight - sizes[offset].height) / 2),
                                      proposal: ProposedViewSize(sizes[offset]))
                x += sizes[offset].width + spacing
            }
            y += lineHeight + spacing
        }
    }
}
