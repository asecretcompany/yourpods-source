import SwiftUI

/// The layout decisions of the sponsors block ("Sponsors heard in this episode"), as pure functions of the names: nothing here reads a
/// store, a setting or the player. Sponsor names are data: they are drawn and spoken as the server sent them, never translated.
enum UltraSponsorsLayout {

    /// The names in the order they were heard; none for a response with no `sponsors` (nil) or an empty list.
    static func names(_ sponsors: [UltraSponsor]?) -> [String] {
        (sponsors ?? []).map(\.name)
    }

    /// The names on one line, "GiveDirectly · Fin · LMNT". Each dot is joined to the name before it with a no-break space (U+00A0), so
    /// when the line wraps a dot ends a line and never starts the next one. VoiceOver reads the list label instead (`spoken`).
    static func line(_ names: [String]) -> String {
        names.joined(separator: "\u{00A0}· ")
    }

    /// The names as the locale's own list, for VoiceOver: "GiveDirectly, Fin, LMNT, Wispr Flow, and Shop" in en_US. Not catalog copy:
    /// the joining words come from Foundation's list format, and the names are never translated.
    static func spoken(_ names: [String], locale: Locale = .current) -> String {
        names.formatted(.list(type: .and).locale(locale))
    }
}

/// "Sponsors heard in this episode": the last block of Ultra's summary section, a disclosure with the sponsors' names on one line and
/// a footnote. It names no link and no offer, and it says nothing about ads being skipped, blocked or removed.
///
/// The expanded state is the synced setting `ultraSponsorsCollapsed` (inverted): one choice per listener, on every Ultra episode and
/// every device. That setting is a pick the moment it is written, so only a toggle of the disclosure may write it (`expanded`'s setter):
/// never on appear, never from a default, never when the view is created. Without a `SettingsManager` (a Mac sheet inherits no
/// environment) the block starts expanded and keeps its state locally.
///
/// With no names the body is `EmptyView`, so there is no header and no height. The results view's body runs on every playback tick:
/// the block takes only the names (`Equatable` on them), so the one value SwiftUI compares between ticks is that array, and its own
/// work stays in its body. The call site does not wrap it in `.equatable()`: an `EquatableView` is a child of the summary's stack even
/// when its content is empty, which puts a spacing gap under the caveat of every episode that has no sponsors (measured in
/// `UltraSponsorsSectionTests`).
struct UltraSponsorsSection: View {
    nonisolated let names: [String]

    @Environment(SettingsManager.self) private var settings: SettingsManager?
    @Environment(\.locale) private var locale
    @State private var localExpanded = true

    var body: some View {
        if names.isEmpty {
            EmptyView()
        } else {
            let expanded = Self.expanded(settings: settings, local: $localExpanded)
            DisclosureGroup(isExpanded: expanded) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(UltraSponsorsLayout.line(names))
                        .textSelection(.enabled)
                        .font(.body)
                        .accessibilityLabel(UltraSponsorsLayout.spoken(names, locale: locale))
                    Text(UltraResultsCopy.sponsorsFootnote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text(expanded.wrappedValue ? UltraResultsCopy.sponsorsHeading : UltraResultsCopy.sponsorsHeadingCollapsed(count: names.count))
                    .font(.headline)
                    // A disclosure's label takes the accent colour outside a List (the hierarchical `.primary` style still draws it blue); the
                    // other headings of the results are the primary colour.
                    .foregroundStyle(Color.primary)
                    // A disclosure's label sits in a button, which centres multi-line text (a wrapped German heading put "(5)" alone,
                    // centred, on line 2): lead, and take the whole row so a long heading is not inset.
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }

    /// The disclosure's state: the inverse of the synced `ultraSponsorsCollapsed` when there are settings, else `local`.
    ///
    /// The setter is the one place this view writes the synced key, and a write is a pick that goes to the listener's other devices.
    /// A set to the state already shown writes nothing, so nothing but a real toggle can pick it.
    static func expanded(settings: SettingsManager?, local: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { settings.map { !$0.ultraSponsorsCollapsed } ?? local.wrappedValue },
            set: { expanded in
                guard let settings else {
                    local.wrappedValue = expanded
                    return
                }
                let collapsed = !expanded
                guard collapsed != settings.ultraSponsorsCollapsed else { return }
                settings.ultraSponsorsCollapsed = collapsed
            })
    }
}

extension UltraSponsorsSection: Equatable {
    /// Two blocks are the same while their names are. The environment and the local state redraw the block from inside.
    nonisolated static func == (lhs: UltraSponsorsSection, rhs: UltraSponsorsSection) -> Bool {
        lhs.names == rhs.names
    }
}
