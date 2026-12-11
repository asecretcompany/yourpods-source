import SwiftUI
import XCTest
@testable import YourPods

/// The Follow button's drawing.
/// - It hugs its words: "+ Follow" stays a small capsule beside a search result's title, and over a Top Shows card's artwork the
///   "+" stays a small circle rather than a bar across the picture.
/// - On a search row the long failed and needs-password words go on their own line under the title, so the title keeps its
///   width on a phone in every phase.
/// - The words meet WCAG AA contrast on their capsule in light and dark.
///
/// Set `TEST_RUNNER_FOLLOW_RENDERS=1` on `xcodebuild test` to keep the renders in the result bundle for a look.
@MainActor
final class FollowButtonLabelTests: XCTestCase {

    private static let rowWidth: CGFloat = 390     // an iPhone's width, what a search result row is offered
    private static let artworkWidth: CGFloat = 128 // what the card's 132 pt artwork frame offers, less its padding
    private static let allPhases: [RowFollowModel.Phase] = [.idle, .following, .followed, .needsPassword, .failed]

    private func size(_ phase: RowFollowModel.Phase, _ style: FollowButtonStyle, offered width: CGFloat,
                      dynamicType: DynamicTypeSize = .large) -> CGSize {
        let host = UIHostingController(rootView: FollowButtonLabel(phase: phase, style: style).dynamicTypeSize(dynamicType))
        return host.sizeThatFits(in: CGSize(width: width, height: 1_000))
    }

    // MARK: - Hugging

    func test_rowCapsule_isCompact_inEveryPhase() {
        for phase in Self.allPhases {
            let width = size(phase, .row, offered: Self.rowWidth).width
            XCTAssertLessThan(width, 140, "\(phase) on a search row is \(width) pt wide; it should hug its icon and word")
            XCTAssertGreaterThanOrEqual(width, 44, "\(phase): the hit target is at least 44 pt")
        }
        for phase in [RowFollowModel.Phase.failed, .needsPassword] {
            XCTAssertLessThanOrEqual(size(phase, .row, offered: Self.rowWidth).width, 60,
                                     "\(phase) on a row is an icon; its words go under the title")
        }
    }

    func test_shortPhases_hugTheirContent_overArtwork() {
        for phase in [RowFollowModel.Phase.idle, .following, .followed] {
            let size = size(phase, .overlay, offered: Self.artworkWidth)
            XCTAssertLessThanOrEqual(size.width, 60, "\(phase) over a card's artwork is \(size.width) pt wide; it should be a small circle")
            XCTAssertGreaterThanOrEqual(size.width, 44)
            XCTAssertGreaterThanOrEqual(size.height, 44)
        }
    }

    func test_longPhases_overArtwork_areCapped_soTheyWrap() {
        for phase in [RowFollowModel.Phase.failed, .needsPassword] {
            XCTAssertLessThanOrEqual(size(phase, .overlay, offered: Self.artworkWidth).width, 124, "\(phase) over artwork")
        }
    }

    // MARK: - The search row keeps its title

    /// Records the width the title was laid out at.
    private final class Measured { var titleWidth: CGFloat = 0 }

    /// A search row as `SearchResultRow` draws it: the real `SearchResultRowContent` (as its preview button's label) and Follow,
    /// laid out by the real `FollowRowLayout`.
    /// `outerDynamicType` and `outerLocale` stand in for the device the tests run on: the measurement must not depend on them.
    private func titleWidth(in phase: RowFollowModel.Phase, rowWidth: CGFloat,
                            outerDynamicType: DynamicTypeSize = .large, outerLocale: Locale = Locale(identifier: "en_US")) -> CGFloat {
        let measured = Measured()
        let result = PodcastSearchResult(title: "The Daily Podcast About Everything That Happened Today",
                                         feedUrl: "https://example.com/feed.xml", artworkUrl: nil, author: "A Publisher",
                                         genre: nil, description: nil, websiteUrl: nil)
        let preview = Button {} label: {
            SearchResultRowContent(result: result, titleWidth: { measured.titleWidth = $0 })
        }
        .buttonStyle(.plain)
        let control = FollowControl(phase: phase, style: .row, title: "T",
                                    isPressable: RowFollowModel.isPressable(phase, hasImporter: true), hasImporter: true) {}
        // Pinned to the size and language the ranges are for, as `size()` pins its text size.
        let row = FollowRowLayout(phase: phase, control: control, preview: preview).frame(width: rowWidth)
            .dynamicTypeSize(.large)
            .environment(\.locale, Locale(identifier: "en_US"))

        let host = UIHostingController(rootView: row
            .dynamicTypeSize(outerDynamicType)
            .environment(\.locale, outerLocale))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: rowWidth, height: 600))
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        for _ in 0..<20 where measured.titleWidth == 0 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date())    // one pass of the run loop: a poll, not a wait
        }
        window.isHidden = true
        return measured.titleWidth
    }

    /// The title's width on a 390 pt phone row, as ranges with a little slack: a floor so Follow never squeezes the title, and a
    /// ceiling so a row that loses its chevron or changes its measures fails here too.
    func test_searchRow_keepsTheTitleWide_inEveryPhase() {
        let ranges: [(RowFollowModel.Phase, ClosedRange<CGFloat>)] = [
            (.idle, 105...145), (.following, 105...145), (.followed, 105...125),
            (.failed, 170...200), (.needsPassword, 170...200),    // an icon-only capsule; the words go under the title
        ]
        for (phase, range) in ranges {
            let width = titleWidth(in: phase, rowWidth: Self.rowWidth)
            XCTAssertGreaterThan(width, 0, "\(phase): the title was never laid out")
            XCTAssertTrue(range.contains(width), "\(phase): the title has \(width) pt on a \(Self.rowWidth) pt row; expected \(range)")
        }
    }

    /// The ranges above are for the default text size in English. The measurement pins both, so a simulator set to a larger text
    /// size or another language measures the same row.
    func test_titleWidth_isTheSame_whateverTheDevicesTextSizeAndLanguage() {
        for phase in [RowFollowModel.Phase.idle, .failed] {
            let pinned = titleWidth(in: phase, rowWidth: Self.rowWidth)
            for (size, locale) in [(DynamicTypeSize.accessibility3, Locale(identifier: "de_DE")), (.xSmall, Locale(identifier: "ja_JP"))] {
                XCTAssertEqual(titleWidth(in: phase, rowWidth: Self.rowWidth, outerDynamicType: size, outerLocale: locale), pinned,
                               accuracy: 0.5, "\(phase) at \(size) in \(locale.identifier)")
            }
        }
    }

    // MARK: - Contrast

    /// WCAG relative luminance of an sRGB colour (components 0...1, gamma-encoded).
    private func luminance(_ c: (r: Double, g: Double, b: Double)) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    /// `color` at `alpha` (times its own opacity) laid over `base`.
    private func over(_ color: Color, alpha: Double, base: (r: Double, g: Double, b: Double),
                      _ scheme: ColorScheme) -> (r: Double, g: Double, b: Double) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let resolved = color.resolve(in: environment)
        let a = alpha * Double(resolved.opacity)
        return (Double(resolved.red) * a + base.r * (1 - a),
                Double(resolved.green) * a + base.g * (1 - a),
                Double(resolved.blue) * a + base.b * (1 - a))
    }

    func test_rowWords_meetAAContrast_onTheirCapsule_inLightAndDark() {
        // The row sits on the results card; its glass is taken as white in light and black in dark.
        let bases: [(ColorScheme, (r: Double, g: Double, b: Double))] = [(.light, (1, 1, 1)), (.dark, (0, 0, 0))]
        // Disabled phases too: "Following" is the status the listener reads, and the control is not dimmed for being disabled.
        for phase in Self.allPhases {
            for (scheme, base) in bases {
                let fill = over(FollowButtonLabel.tint(phase), alpha: FollowButtonLabel.fillOpacity, base: base, scheme)
                let words = over(FollowButtonLabel.wordColor(phase), alpha: 1, base: fill, scheme)
                let (l1, l2) = (luminance(words), luminance(fill))
                let ratio = (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(phase) in \(scheme): the words are \(String(format: "%.2f", ratio)):1 on their capsule")
            }
        }
    }

    // MARK: - Every phase draws

    func test_everyPhase_renders_inLightAndDark() throws {
        let keep = ProcessInfo.processInfo.environment["FOLLOW_RENDERS"] == "1"
        for scheme in [ColorScheme.light, .dark] {
            for dynamicType in [DynamicTypeSize.large, .accessibility5] {
                for phase in Self.allPhases {
                    for hasImporter in phase == .needsPassword ? [true, false] : [true] {
                        let image = try render(phase, hasImporter: hasImporter, scheme: scheme, dynamicType: dynamicType)
                        XCTAssertGreaterThanOrEqual(image.size.width, 44)
                        XCTAssertGreaterThanOrEqual(image.size.height, 44, "\(phase) drew nothing")
                        if keep {
                            let attachment = XCTAttachment(image: image)
                            attachment.name = "follow-\(scheme == .dark ? "dark" : "light")-\(dynamicType == .large ? "default" : "AX5")-\(phase)\(hasImporter ? "" : "-noImporter")"
                            attachment.lifetime = .keepAlways
                            add(attachment)
                        }
                    }
                }
            }
        }
    }

    /// One phase as a phone shows it: a search row at 390 pt and a Top Shows card, with the control disabled as the real one is.
    private func render(_ phase: RowFollowModel.Phase, hasImporter: Bool, scheme: ColorScheme,
                        dynamicType: DynamicTypeSize) throws -> UIImage {
        let pressable = RowFollowModel.isPressable(phase, hasImporter: hasImporter)
        let rowControl = FollowControl(phase: phase, style: .row, title: "T", isPressable: pressable, hasImporter: hasImporter) {}
        let cardControl = FollowControl(phase: phase, style: .overlay, title: "T", isPressable: pressable, hasImporter: hasImporter) {}
        let result = PodcastSearchResult(title: "The Daily Podcast About Everything", feedUrl: "https://example.com/feed.xml",
                                         artworkUrl: nil, author: "A Publisher", genre: nil, description: nil, websiteUrl: nil)
        let preview = Button {} label: { SearchResultRowContent(result: result) }.buttonStyle(.plain)
        let sheet = VStack(alignment: .leading, spacing: 12) {
            FollowRowLayout(phase: phase, control: rowControl, preview: preview)
            RoundedRectangle(cornerRadius: 10).fill(.gray.opacity(0.5))
                .frame(width: 132, height: 132)
                .overlay(alignment: .top) {
                    cardControl
                        .padding(2)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(width: 132, height: 132, alignment: .bottomTrailing)
                }
                .padding(.horizontal)
        }
        .padding(.vertical)
        .frame(width: Self.rowWidth)
        .background(scheme == .dark ? Color.black : Color.white)
        .environment(\.colorScheme, scheme)
        .dynamicTypeSize(dynamicType)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2
        return try XCTUnwrap(renderer.uiImage, "\(phase) produced no image")
    }
}
