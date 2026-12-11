import XCTest
@testable import YourPods

/// The choice between the Ultra yearly and monthly plans: `UltraPlanPicker` draws two rows from plain values, yearly
/// first, and its words come from pure builders, tested here. The same spoken row label names the setup card's dialog buttons.
final class UltraPlanPickerTests: XCTestCase {

    private let english = Locale(identifier: "en_US")
    private let yearly = UltraYearlyPrice(display: "$8.50", savingPercent: 29)
    private let yearlyNoSaving = UltraYearlyPrice(display: "$8.50", savingPercent: nil)

    func test_theRows_areYearlyFirst() {
        XCTAssertEqual(UltraPlanPicker.order, [.yearly, .monthly])
    }

    /// Each row's price line is its own plan's App Store price with its own period.
    func test_thePriceLine_isThePlansPrice_perItsPeriod() {
        let rows: [(plan: UltraPlan, line: String)] = [(.yearly, "$8.50 per year"), (.monthly, "$1.00 per month")]
        for row in rows {
            let line = UltraPlanPicker.priceLine(for: row.plan, monthlyPrice: "$1.00", yearly: yearly, locale: english)
            XCTAssertEqual(String(localized: line), row.line, "\(row.plan)")
        }
    }

    /// "Save N%" is on the yearly row only, and only when the two prices give a saving of at least 1%.
    func test_theSaving_isOnTheYearlyRowOnly() {
        let rows: [(name: String, plan: UltraPlan, yearly: UltraYearlyPrice, saving: String?)] = [
            ("yearly, 29%", .yearly, yearly, "Save 29%"),
            ("yearly, no saving", .yearly, yearlyNoSaving, nil),
            ("monthly", .monthly, yearly, nil),
        ]
        for row in rows {
            let saving = UltraPlanPicker.saving(for: row.plan, yearly: row.yearly, locale: english)
            XCTAssertEqual(saving.map { String(localized: $0) }, row.saving, row.name)
        }
    }

    /// What VoiceOver hears for a row, and what the setup card's dialog buttons say: the plan, its price line, and the saving where there
    /// is one, as one thought.
    func test_theRowLabel_isThePlanItsPriceAndItsSaving() {
        let rows: [(name: String, plan: UltraPlan, yearly: UltraYearlyPrice, label: String)] = [
            ("yearly, 29%", .yearly, yearly, "Yearly, $8.50 per year, Save 29%"),
            ("yearly, no saving", .yearly, yearlyNoSaving, "Yearly, $8.50 per year"),
            ("monthly", .monthly, yearly, "Monthly, $1.00 per month"),
        ]
        for row in rows {
            XCTAssertEqual(UltraPlanPicker.rowLabel(for: row.plan, monthlyPrice: "$1.00", yearly: row.yearly, locale: english), row.label,
                           row.name)
        }
    }

    // MARK: - Source

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The code of `path` with comments and strings blanked and every space removed.
    private func compact(_ path: String) throws -> String {
        String(SourceScanning.masked(try source(path))).filter { !$0.isWhitespace }
    }

    /// VoiceOver: each row is one button, read as one element with the spoken label, the selected one marked selected; the mark is not
    /// read; the two rows are one group named "Choose your plan". Dynamic Type: no fixed height and no single-line limit, so the rows
    /// wrap at the largest sizes instead of clipping.
    func test_thePicker_isOneButtonPerRow_readAsOne_andWraps() throws {
        let code = try compact("YourPods/YourPods/Views/Ultra/UltraPlanPicker.swift")
        let text = try source("YourPods/YourPods/Views/Ultra/UltraPlanPicker.swift")
        for needle in ["ForEach(Self.order", "Button{onSelect(plan)}", ".accessibilityHidden(true)",
                       ".accessibilityElement(children:.combine)",
                       ".accessibilityLabel(Self.rowLabel(for:plan,monthlyPrice:monthlyPrice,yearly:yearly))",
                       ".accessibilityAddTraits(isSelected?.isSelected:[])",
                       ".accessibilityElement(children:.contain)", ".accessibilityLabel(String(localized:UltraOfferCopy.planChoose))",
                       "\"checkmark.circle.fill\"", "\"circle\""] {
            XCTAssertTrue(code.contains(needle) || text.contains(needle), "the picker must contain \(needle)")
        }
        for banned in [".frame(height:", ".frame(minHeight:", ".frame(maxHeight:", ".lineLimit(1)"] {
            XCTAssertFalse(code.contains(banned), "no \(banned): rows wrap at AX5")
        }
        XCTAssertGreaterThanOrEqual(text.components(separatedBy: "#Preview(").count - 1, 2, "a preview for each selection")
    }

    // MARK: - The Choose Pro or Ultra card

    /// The card draws the plan choice above Get Ultra where `yearlyShown` allows, and its header price, renewal sentence and Get Ultra's
    /// spoken label follow the plan Get Ultra buys. The plan screen hands it the model's yearly price, the plan it will buy and its
    /// `select(_:)`, and preselects yearly every time it appears.
    func test_theUltraCard_drawsTheChoice_andThePlanScreenFeedsItFromTheModel() throws {
        let card = try compact("YourPods/YourPods/Views/Ultra/UltraPlanCard.swift")
        XCTAssertEqual(card.components(separatedBy: "UltraPlanPicker(").count - 1, 1, "one plan choice")
        for needle in ["Self.yearlyShown(for:content,yearlyPrice:yearlyPrice)",
                       "UltraOfferContent.subscribe(price:price,yearlyPrice:yearly,selectedPlan:selectedPlan)",
                       "TierCard(name:UltraOfferCopy.title,price:UltraOfferCopy.price(subscription.price,plan:subscription.plan))",
                       "Text(UltraOfferCopy.renewal(for:subscription.plan))",
                       // The choice waits while Get Ultra does: a pick mid-purchase would relabel Get Ultra while the other plan is bought.
                       "UltraPlanPicker(monthlyPrice:price,yearly:yearly,selected:subscription.plan,onSelect:onSelectPlan).disabled(isBuying)",
                       ".accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price:subscription.price,plan:subscription.plan))"] {
            XCTAssertTrue(card.contains(needle), "the card must contain \(needle)")
        }
        let picker = try XCTUnwrap(card.range(of: "UltraPlanPicker("))
        let action = try XCTUnwrap(card.range(of: "action\n".filter { !$0.isWhitespace } + "if"), "the action follows the choice")
        XCTAssertLessThan(picker.lowerBound, action.lowerBound, "the choice is above Get Ultra")

        let screen = try compact("YourPods/YourPods/Views/ProPaywallView.swift")
        for needle in ["yearlyPrice:ultraOfferModel?.yearlyPrice", "selectedPlan:ultraOfferModel?.planToBuy??.monthly",
                       "onSelectPlan:{ultraOfferModel?.select($0)}", ".onAppear{ultraOfferModel?.select(.yearly)}"] {
            XCTAssertTrue(screen.contains(needle), "the plan screen must contain \(needle)")
        }
    }
}
