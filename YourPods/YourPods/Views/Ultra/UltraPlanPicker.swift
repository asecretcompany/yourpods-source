import SwiftUI

/// The choice between the Ultra yearly and monthly plans, drawn where Ultra is bought while the yearly plan is offered:
/// the Settings offer sheet and the Choose Pro or Ultra card. Plain values in, the pick out: it knows no model and no store, and the
/// presenter decides what Subscribe buys.
///
/// Two rows, yearly first, each one button: a selection mark, the plan's name and its price line, and on the yearly row the saving when
/// there is one. For VoiceOver each row is one element with one spoken label ("Yearly, $8.50 per year, Save 29%"), the selected row
/// carries the selected trait, the mark is not read, and the two rows are one group named "Choose your plan". Nothing has a fixed height,
/// so the rows wrap at the largest Dynamic Type sizes.
struct UltraPlanPicker: View {
    /// The monthly plan's App Store price, e.g. "$1.00".
    let monthlyPrice: String
    /// The yearly plan's App Store price and its saving.
    let yearly: UltraYearlyPrice
    /// The row drawn as selected.
    let selected: UltraPlan
    let onSelect: (UltraPlan) -> Void

    /// The selection marks share one width that grows with the text, so both names start at the same edge at every size.
    @ScaledMetric(relativeTo: .title3) private var markWidth: CGFloat = 28

    /// The rows in reading order: yearly first.
    nonisolated static let order: [UltraPlan] = [.yearly, .monthly]

    /// The row's price line: the plan's own App Store price with its own period.
    nonisolated static func priceLine(for plan: UltraPlan, monthlyPrice: String, yearly: UltraYearlyPrice,
                                      locale: Locale = .current) -> LocalizedStringResource {
        UltraOfferCopy.price(plan == .yearly ? yearly.display : monthlyPrice, plan: plan, locale: locale)
    }

    /// "Save N%" on the yearly row, when the two prices give a saving; nil on the monthly row.
    nonisolated static func saving(for plan: UltraPlan, yearly: UltraYearlyPrice, locale: Locale = .current) -> LocalizedStringResource? {
        guard plan == .yearly, let percent = yearly.savingPercent else { return nil }
        return UltraOfferCopy.saving(percent, locale: locale)
    }

    /// The row's one spoken label, and the setup card's dialog button for the plan: the name, the price line and the saving, each
    /// `String(localized:)`, joined as one thought.
    nonisolated static func rowLabel(for plan: UltraPlan, monthlyPrice: String, yearly: UltraYearlyPrice,
                                     locale: Locale = .current) -> String {
        let parts = [UltraOfferCopy.planName(plan, locale: locale), priceLine(for: plan, monthlyPrice: monthlyPrice, yearly: yearly, locale: locale)]
            + [saving(for: plan, yearly: yearly, locale: locale)].compactMap { $0 }
        return parts.map { String(localized: $0) }.joined(separator: ", ")
    }

    var body: some View {
        VStack(spacing: 10) {
            ForEach(Self.order, id: \.self) { plan in
                row(plan)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: UltraOfferCopy.planChoose))
    }

    /// One plan's button. The selected trait sits beside the fill, outline and mark that draw the selection (SelectionTraitGuardTests).
    private func row(_ plan: UltraPlan) -> some View {
        let isSelected = plan == selected
        return Button { onSelect(plan) } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: markWidth)
                    .accessibilityHidden(true)
                texts(plan)
            }
            .padding(12)
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(isSelected ? 0.16 : 0.08)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.rowLabel(for: plan, monthlyPrice: monthlyPrice, yearly: yearly))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The plan's name, its saving and its price line.
    private func texts(_ plan: UltraPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // The saving sits beside the name while both fit, and under it when they do not (large text, long languages).
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    name(plan)
                    savingBadge(plan)
                }
                VStack(alignment: .leading, spacing: 4) {
                    name(plan)
                    savingBadge(plan)
                }
            }
            Text(Self.priceLine(for: plan, monthlyPrice: monthlyPrice, yearly: yearly))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func name(_ plan: UltraPlan) -> some View {
        Text(UltraOfferCopy.planName(plan))
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func savingBadge(_ plan: UltraPlan) -> some View {
        if let saving = Self.saving(for: plan, yearly: yearly) {
            Text(saving)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().strokeBorder(.tint, lineWidth: 1))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#if DEBUG
/// The picker with `initial` selected; a tap moves the selection, as the offer model's `select(_:)` does.
private struct UltraPlanPickerPreview: View {
    @State var selected: UltraPlan
    var body: some View {
        UltraPlanPicker(monthlyPrice: "$1.00", yearly: UltraYearlyPrice(display: "$8.50", savingPercent: 29), selected: selected,
                        onSelect: { selected = $0 })
            .padding()
    }
}

#Preview("Plan picker, yearly selected") {
    UltraPlanPickerPreview(selected: .yearly)
}

#Preview("Plan picker, monthly selected") {
    UltraPlanPickerPreview(selected: .monthly)
}

#Preview("Plan picker, largest text") {
    UltraPlanPickerPreview(selected: .yearly)
        .environment(\.dynamicTypeSize, .accessibility5)
}
#endif
