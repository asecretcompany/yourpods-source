import SwiftUI

/// The people on an episode, one outlined chip each (web `UltraRoster`): the name, and a small "host" or "guest" beside it for those
/// two roles. Any other role is the name alone. The roster says who is on the episode, never which voice is whose.
///
/// The chips wrap onto lines of their own and never overflow: a long name wraps inside its chip, even at AX5. Each chip is one
/// VoiceOver element ("Dana Reyes, host"). The view reads no store, run or player.
struct UltraRosterChips: View {
    let people: [UltraPerson]
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        UltraRosterLayout(spacing: 8) {
            ForEach(Array(people.enumerated()), id: \.offset) { _, person in
                chip(for: person)
            }
        }
    }

    private func chip(for person: UltraPerson) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(person.name)
                .font(.subheadline)
            if let role = UltraResultsCopy.roleLabel(person.role) {
                Text(role)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().strokeBorder(contrast == .increased ? Color.secondary : Color.primary.opacity(0.15), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// Lays chips out left to right and starts a new line when one does not fit, each line starting at the leading edge. The line
/// breaking is `FeedPersonsWrappingLayout`'s (`FeedPersonsView.swift`): each chip is proposed the line's width, so a long name wraps
/// inside its chip, and a chip that is still wider is alone on its line (`lines(widths:lineWidth:spacing:)`, a pure function with
/// its own table test). That layout is private and centres its lines, so this is its own.
struct UltraRosterLayout: Layout {
    var spacing: CGFloat

    /// A chip's size, never wider than the line, so a long name wraps inside its chip instead of overflowing.
    private func size(of subview: LayoutSubview, width: CGFloat) -> CGSize {
        subview.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
    }

    /// The chip indices on each line, left to right, given each chip's measured width. A chip joins the current line while the line's
    /// widths and the gaps between them stay within `lineWidth`, and starts the next line otherwise. So a chip wider than `lineWidth`
    /// is alone on its line, an infinite `lineWidth` (no width proposed) is one line, and no chips are no lines. Order is kept.
    static func lines(widths: [CGFloat], lineWidth: CGFloat, spacing: CGFloat) -> [[Int]] {
        var lines: [[Int]] = []
        var x: CGFloat = 0
        for (index, width) in widths.enumerated() {
            if lines.isEmpty || x + width > lineWidth {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append(index)
            x += width + spacing
        }
        return lines
    }

    private func lines(for subviews: Subviews, width: CGFloat) -> [[Int]] {
        Self.lines(widths: subviews.map { size(of: $0, width: width).width }, lineWidth: width, spacing: spacing)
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
        // An infinite proposal has no width to fill: report what the chips need.
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        return CGSize(width: proposedWidth ?? widest, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(for: subviews, width: bounds.width) {
            let sizes = line.map { size(of: subviews[$0], width: bounds.width) }
            var x = bounds.minX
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
