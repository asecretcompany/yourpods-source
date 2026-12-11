import SwiftUI

/// The "Listen everywhere" sheet (spec: Getting-Started Checklist, section D), opened from the card's See How: the everywhere
/// picture, then one row for each other place YourPods plays (an icon, a name and one line), then one honest line about where the
/// listener's place lives, by sync mode.
///
/// It takes plain values and reads only environment key paths (`\.dismiss`, `\.dynamicTypeSize`), because on the Mac a sheet
/// is a window that inherits no environment object. Every Mac mention follows `macIsOnTheAppStore`. The words come from
/// `EverywhereRows`; the sheet holds none of its own.
///
/// VoiceOver: the picture is one image with its label; each row is one element, its icon silent and its name a heading, so the
/// headings rotor walks the rows. The App Store row is a link with a hint that says where it goes.
struct EverywhereSheet: View {
    let device: SyncChoiceDevice
    let syncMode: GetStartedSyncMode
    let macIsOnTheAppStore: Bool

    @Environment(\.dismiss) private var dismiss
    /// The icon column, growing with the text size so a large glyph never crowds the name.
    @ScaledMetric(relativeTo: .title2) private var iconWidth: CGFloat = 40
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Edge to edge: the line comes in from one side of the sheet and goes out the other.
                    EverywhereVisual(macIsOnTheAppStore: macIsOnTheAppStore)
                        .padding(.top, 8)
                        .padding(.bottom, 28)

                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(EverywhereRows.rows(device: device, macIsOnTheAppStore: macIsOnTheAppStore), id: \.kind) { row in
                            rowView(row)
                        }
                    }
                    .padding(.horizontal, 20)

                    Divider()
                        .padding(.horizontal, 20)
                        .padding(.vertical, 24)

                    Text(verbatim: EverywhereRows.closingLine(syncMode: syncMode))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 24)
                }
            }
            .navigationTitle(GetStartedCopy.title(.everywhere, isOptional: false))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
        }
        // A Mac sheet is a window: as wide as `UltraOfferSheet` and `SyncSetupView` (480), a little shorter than their 560
        // because it holds less.
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    /// One place: the App Store row is a link; the others are plain.
    @ViewBuilder
    private func rowView(_ row: EverywhereRow) -> some View {
        if let link = row.link {
            Link(destination: link) {
                rowContent(row, opensOutside: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint(EverywhereRows.platformsHint)
        } else {
            rowContent(row, opensOutside: false)
        }
    }

    /// The icon centred beside the name and its line, and for the link an arrow that says it leaves the app. At accessibility
    /// sizes the icon and arrow sit on their own line above the words, which then get the full width (beside a scaled icon
    /// column they would wrap a word or two a line). Read as one element.
    private func rowContent(_ row: EverywhereRow, opensOutside: Bool) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        rowIcon(row)
                        Spacer(minLength: 12)
                        if opensOutside { outsideArrow }
                    }
                    rowWords(row)
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    rowIcon(row)
                        .frame(width: iconWidth)
                    rowWords(row)
                    if opensOutside { outsideArrow }
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func rowIcon(_ row: EverywhereRow) -> some View {
        Image(systemName: row.systemImage)
            .font(.title2)
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }

    private func rowWords(_ row: EverywhereRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.name)
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: row.line)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var outsideArrow: some View {
        Image(systemName: "arrow.up.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }
}
