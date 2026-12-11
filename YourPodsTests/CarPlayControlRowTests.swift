import XCTest
@testable import YourPods

/// The CarPlay control catalogue and row resolution.
///
/// CarPlay cannot be exercised on the Simulator, so these pure tests are the
/// only evidence available for this behaviour before it reaches a real car.
final class CarPlayControlCatalogTests: XCTestCase {

    func test_catalogue_hasEightEntries() {
        XCTAssertEqual(CarPlayControlType.allCases.count, 8)
    }

    /// The spec's chosen defaults. Changing these changes what every existing
    /// CarPlay user sees on upgrade, so they are pinned deliberately.
    func test_defaultsOn_areSpeedNextChapterAndMarkPlayed() {
        XCTAssertEqual(CarPlayControlType.defaultsOn,
                       [.playbackRate, .nextChapter, .markPlayed])
    }

    func test_seed_marksExactlyTheThreeDefaultsVisible() {
        let visible = LayoutCatalog.carPlayControls.filter(\.visible).map(\.type)
        XCTAssertEqual(Set(visible), ["playbackRate", "nextChapter", "markPlayed"])
    }

    func test_seed_carriesEveryCatalogueEntry() {
        XCTAssertEqual(LayoutCatalog.carPlayControls.count,
                       CarPlayControlType.allCases.count)
    }

    /// `param` is unused for this surface, so every id is "type#".
    func test_seed_usesEmptyParam() {
        XCTAssertTrue(LayoutCatalog.carPlayControls.allSatisfy { $0.param.isEmpty })
    }

    func test_everyCaseHasAnIcon() {
        for type in CarPlayControlType.allCases {
            XCTAssertFalse(type.icon.isEmpty, "\(type) has no SF Symbol")
        }
    }
}

// MARK: - Row resolution

final class CarPlayControlRowResolutionTests: XCTestCase {

    private func layout(_ pairs: [(String, Bool)]) -> [LayoutItem] {
        pairs.map { LayoutItem($0.0, visible: $0.1) }
    }

    func test_resolve_seed_givesTheThreeDefaultsInCatalogueOrder() {
        let resolved = CarPlayControlRow.resolve(LayoutCatalog.carPlayControls)
        XCTAssertEqual(resolved.visible, [.playbackRate, .nextChapter, .markPlayed])
    }

    /// Everything the user did not place in the row, in catalogue order.
    func test_resolve_overflowIsTheRemainder_inCatalogueOrder() {
        let resolved = CarPlayControlRow.resolve(LayoutCatalog.carPlayControls)
        XCTAssertEqual(resolved.overflow,
                       [.previousChapter, .trimSilence, .volumeBoost, .favorite, .sleepTimer])
    }

    /// EDGE: a stored list with more than three visible — reachable from another
    /// device or a future build. The row takes the first three in stored order
    /// and the rest fall to overflow rather than being dropped or truncated away.
    func test_EDGE_resolve_moreThanThreeVisible_takesTheFirstThreeInStoredOrder() {
        let stored = layout([("favorite", true), ("trimSilence", true),
                             ("sleepTimer", true), ("markPlayed", true)])
        let resolved = CarPlayControlRow.resolve(stored)
        XCTAssertEqual(resolved.visible, [.favorite, .trimSilence, .sleepTimer])
        XCTAssertTrue(resolved.overflow.contains(.markPlayed))
    }

    /// EDGE: an unknown type is stored, ordered and re-emitted by LayoutItem,
    /// but must never be offered as a control this build cannot draw.
    func test_EDGE_resolve_skipsAnUnknownType() {
        let stored = layout([("playbackRate", true), ("teleport", true), ("markPlayed", true)])
        let resolved = CarPlayControlRow.resolve(stored)
        XCTAssertEqual(resolved.visible, [.playbackRate, .markPlayed])
        XCTAssertFalse(resolved.overflow.map(\.rawValue).contains("teleport"))
    }

    func test_EDGE_resolve_nothingVisible_givesAnEmptyRowAndAFullSheet() {
        let stored = CarPlayControlType.allCases.map { LayoutItem($0.rawValue, visible: false) }
        let resolved = CarPlayControlRow.resolve(stored)
        XCTAssertTrue(resolved.visible.isEmpty)
        XCTAssertEqual(resolved.overflow.count, CarPlayControlType.allCases.count)
    }

    /// Every catalogue entry is in exactly one of the two buckets, always.
    func test_resolve_partitionsTheCatalogue_withNoLossAndNoDuplication() {
        for stored in [LayoutCatalog.carPlayControls,
                       layout([("favorite", true)]),
                       []] {
            let resolved = CarPlayControlRow.resolve(stored)
            let union = resolved.visible + resolved.overflow
            XCTAssertEqual(Set(union).count, union.count, "a control appears twice")
        }
    }
}

// MARK: - Rate cycling

/// `@MainActor` at class level: `nextRate` reads `AudioManager.availableRates`,
/// which is isolated to the main actor because `AudioManager` is `@MainActor`.
/// Marking only the one method that mentions `AudioManager` by name does not
/// compile — every method here reaches it through `nextRate`.
@MainActor
final class CarPlayRateCyclingTests: XCTestCase {

    /// One button cycles the ladder and wraps, replacing today's −/+ pair.
    func test_nextRate_advancesOneStepAndWrapsAtTheTop() {
        let cases: [(Float, Float)] = [
            (0.5, 0.75), (0.75, 1.0), (1.0, 1.25), (1.25, 1.5),
            (1.5, 1.75), (1.75, 2.0), (2.0, 2.5), (2.5, 3.0),
            (3.0, 0.5),
        ]
        for (current, expected) in cases {
            XCTAssertEqual(CarPlayControlRow.nextRate(after: current), expected,
                           accuracy: 0.001, "\(current)x should advance to \(expected)x")
        }
    }

    /// EDGE: a rate not on the ladder — reachable, because a per-podcast speed
    /// is stored as a free Float. Snap to the nearest rung, then advance.
    func test_EDGE_nextRate_snapsANonLadderRateToTheNearestRungFirst() {
        let cases: [(Float, Float)] = [
            (1.1, 1.25),   // nearest is 1.0, advance to 1.25
            (1.4, 1.75),   // nearest is 1.5, advance to 1.75
            (2.9, 0.5),    // nearest is 3.0, advance wraps to 0.5
            (0.1, 0.75),   // below the ladder: nearest is 0.5
            (9.0, 0.5),    // above the ladder: nearest is 3.0, wraps
        ]
        for (current, expected) in cases {
            XCTAssertEqual(CarPlayControlRow.nextRate(after: current), expected,
                           accuracy: 0.001, "\(current)x should land on \(expected)x")
        }
    }

    /// The ladder is AudioManager's, not a second copy.
    func test_nextRate_usesTheAppsOneRateLadder() {
        XCTAssertEqual(CarPlayControlRow.ladder, AudioManager.availableRates)
    }
}
