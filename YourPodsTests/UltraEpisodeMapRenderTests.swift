import SwiftUI
import UIKit
import XCTest
@testable import YourPods

/// The episode map is actually drawn (plan 5, R-05). `UltraSurfaceWiringTests` reads the source and `UltraEpisodeMapGeometryTests` the
/// arithmetic, but nothing else runs the `Canvas` closures: a trap or a blank map would first appear on a hand-granted account.
/// This hosts the real view for rest, a lit topic, a lit moment and the two compact maps, at a normal and a zero-width frame, lays it
/// out, renders it, and reads the pixels back. iOS only (`YourPodsTests`): the Mac bundle runs inside the app and compiles no UIKit.
/// The episode strip (task 9) renders here too.
@MainActor
final class UltraEpisodeMapRenderTests: XCTestCase {

    // MARK: - Fixtures (the web test's data: length 10888)

    private static let length = 10888.0
    private static let topics: [[UltraMapSpan]] = [
        [UltraMapSpan(startSec: 950, endSec: 1172), UltraMapSpan(startSec: 2334, endSec: 2466)],
        [UltraMapSpan(startSec: 3000, endSec: 3600)],
    ]
    private static let moments = [UltraMapSpan(startSec: 2864, endSec: 2901), UltraMapSpan(startSec: 5000, endSec: 5060)]
    private static let chapters = [0.0, 831, 1366]

    private func map(_ rows: UltraMapRows, live: UltraMapLive, topics: [[UltraMapSpan]] = UltraEpisodeMapRenderTests.topics) throws
        -> UltraEpisodeMapView {
        let summary = try XCTUnwrap(UltraEpisodeMap.summary(rows: rows, topics: topics, moments: Self.moments, length: Self.length))
        return UltraEpisodeMapView(
            rows: rows, summary: summary, topicSpans: topics, momentSpans: Self.moments, chapterStarts: Self.chapters, live: live,
            text: UltraEpisodeMapText(summary: summary, rows: rows, chapterStarts: Self.chapters, locale: Locale(identifier: "en_US")))
    }

    /// The four states of the brief, as `(name, view)`.
    private func states() throws -> [(name: String, view: UltraEpisodeMapView)] {
        [("rest", try map(.all, live: .rest)),
         ("topic lit", try map(.all, live: .topic(index: 1, playheadSec: 3300))),
         ("moment lit", try map(.all, live: .moment(index: 0, playheadSec: 2880))),
         ("compact topics", try map(.topics, live: .topic(index: 0, playheadSec: 1000))),
         ("compact moments", try map(.moments, live: .moment(index: 1, playheadSec: 5030)))]
    }

    // MARK: - Rendering

    /// RGBA pixels of the view drawn at `width` points, or nil when nothing could be rendered.
    private func pixels<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme = .light) -> [UInt32]? {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme).frame(width: width))
        renderer.scale = 1
        guard let cg = renderer.uiImage?.cgImage, cg.width > 0, cg.height > 0 else { return nil }
        var data = [UInt32](repeating: 0, count: cg.width * cg.height)
        let drew = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        return drew ? data : nil
    }

    /// Whether `pixels` (RGBA bytes read into little-endian `UInt32`s, so each value is `0xAABBGGRR`) holds a pixel within `tolerance`
    /// per channel of `hex` (`0xRRGGBB`, the palette's order). Alpha is ignored.
    private func contains(_ hex: UInt32, in pixels: [UInt32], tolerance: Int = 3) -> Bool {
        let want = (r: Int((hex >> 16) & 0xFF), g: Int((hex >> 8) & 0xFF), b: Int(hex & 0xFF))
        return pixels.contains { px in
            abs(Int(px & 0xFF) - want.r) <= tolerance && abs(Int((px >> 8) & 0xFF) - want.g) <= tolerance
                && abs(Int((px >> 16) & 0xFF) - want.b) <= tolerance
        }
    }

    /// Text alone gives a blank map dozens of distinct pixels, so a count cannot tell a drawn map from an empty one. The tracks' own
    /// paint can: the lane fill, the first two topic slots and the moment colour, from the palette, in the light rest render (the
    /// lit renders composite the dims over the card, so the palette hexes never appear verbatim there).
    func test_theMapAtRest_paintsItsLanesAndItsBlocksInThePalettesColours() throws {
        let rest = try XCTUnwrap(pixels(try map(.all, live: .rest), width: 320, scheme: .light))
        let expected: [(String, UInt32)] = [
            ("the lane fill", UltraEpisodeMapPalette.lane(dark: false)),
            ("topic slot 1", UltraEpisodeMapPalette.fill(slot: 1, dark: false)),
            ("topic slot 2", UltraEpisodeMapPalette.fill(slot: 2, dark: false)),
            ("the moment colour", UltraEpisodeMapPalette.moment(dark: false)),
        ]
        for (name, hex) in expected {
            XCTAssertTrue(contains(hex, in: rest), "\(name) (0x\(String(hex, radix: 16))) is nowhere in the render: the canvases drew nothing")
        }
        // The check can fail: a colour the map never uses is not found.
        XCTAssertFalse(contains(0xFF00FF, in: rest), "magenta is not in the map")
    }

    /// The moment colour alone is a weak probe (a dark text pixel can land within the tolerance), so this compares two renders: the
    /// same light rest map with and without its moments. The moments track paints at least a dozen blocks' worth of that colour, and
    /// the text it removes cannot account for them, so a moments canvas that draws nothing (an inverted `length > 0` guard) leaves
    /// the two counts within a few pixels of each other.
    func test_theMomentsTrack_paintsTheMomentColour_thatTheMapWithoutMomentsLacks() throws {
        let colour = UltraEpisodeMapPalette.moment(dark: false)
        let withMoments = try XCTUnwrap(pixels(try map(.all, live: .rest), width: 320, scheme: .light))
        let summary = try XCTUnwrap(UltraEpisodeMap.summary(rows: .all, topics: Self.topics, moments: [], length: Self.length))
        let bare = UltraEpisodeMapView(
            rows: .all, summary: summary, topicSpans: Self.topics, momentSpans: [], chapterStarts: Self.chapters, live: .rest,
            text: UltraEpisodeMapText(summary: summary, rows: .all, chapterStarts: Self.chapters, locale: Locale(identifier: "en_US")))
        let without = try XCTUnwrap(pixels(bare, width: 320, scheme: .light))
        func matches(_ pixels: [UInt32]) -> Int {
            let want = (r: Int((colour >> 16) & 0xFF), g: Int((colour >> 8) & 0xFF), b: Int(colour & 0xFF))
            return pixels.filter { px in
                abs(Int(px & 0xFF) - want.r) <= 3 && abs(Int((px >> 8) & 0xFF) - want.g) <= 3 && abs(Int((px >> 16) & 0xFF) - want.b) <= 3
            }.count
        }
        XCTAssertGreaterThanOrEqual(matches(withMoments) - matches(without), 8,
                                    "the moments track painted no moment colour: with \(matches(withMoments)), without \(matches(without))")
    }

    func test_everyState_laysOutAndRendersSomething_atANormalWidth() throws {
        for (name, view) in try states() {
            let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 2000))
            XCTAssertGreaterThan(size.width, 0, name)
            XCTAssertGreaterThan(size.height, 40, "\(name): a card with at least a row is taller than its padding")
            let rendered = try XCTUnwrap(pixels(view, width: 320), "\(name): nothing rendered")
            XCTAssertGreaterThanOrEqual(Set(rendered).count, 4,
                                        "\(name): the card, its tracks and its text are more than one flat colour (a blank map has one or two)")
        }
    }

    func test_everyState_survivesAZeroWidthFrame_andAHugeLength() throws {
        for (name, view) in try states() {
            let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 0, height: 2000))
            XCTAssertTrue(size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0, "\(name): \(size)")
            // A zero-width frame may render nothing; what matters is that the canvases' closures run and do not trap.
            _ = pixels(view, width: 0)
            _ = pixels(view, width: 1)
        }
        // A length near the clamp's cap, and a hostile playhead, draw rather than trap.
        let huge = 3_600_000_000.0
        let summary = try XCTUnwrap(UltraEpisodeMap.summary(rows: .all, topics: Self.topics, moments: Self.moments, length: huge))
        for live in [UltraMapLive.rest, .topic(index: 0, playheadSec: .nan), .topic(index: 99, playheadSec: 5), .moment(index: 0, playheadSec: .infinity)] {
            let view = UltraEpisodeMapView(
                rows: .all, summary: summary, topicSpans: Self.topics, momentSpans: Self.moments, chapterStarts: [0, .nan, huge * 2, 5], live: live,
                text: UltraEpisodeMapText(summary: summary, rows: .all, chapterStarts: [0, .nan, huge * 2, 5], locale: Locale(identifier: "en_US")))
            XCTAssertNotNil(pixels(view, width: 320), "\(live)")
        }
    }

    func test_aLitMap_drawsDifferentlyFromTheMapAtRest() throws {
        let rest = try XCTUnwrap(pixels(try map(.all, live: .rest), width: 320))
        let lit: [(String, UltraMapLive)] = [("topic", .topic(index: 1, playheadSec: 3300)), ("moment", .moment(index: 0, playheadSec: 2880))]
        for (name, live) in lit {
            let drawn = try XCTUnwrap(pixels(try map(.all, live: live), width: 320))
            XCTAssertEqual(drawn.count, rest.count, "\(name): lighting a map never changes its size")
            XCTAssertNotEqual(drawn, rest, "\(name): lit looks like rest, so the dims and the playhead drew nothing")
        }
    }

    func test_bothAppearances_andIncreasedContrast_lay_out() throws {
        let view = try map(.all, live: .rest)
        let light = try XCTUnwrap(pixels(view, width: 320, scheme: .light))
        let dark = try XCTUnwrap(pixels(view, width: 320, scheme: .dark))
        XCTAssertNotEqual(light, dark, "the palette follows the appearance")
        // `colorSchemeContrast` is read-only in the environment; the trait is what drives it in a hosted view.
        let host = UIHostingController(rootView: view)
        host.traitOverrides.accessibilityContrast = .high
        XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: 320, height: 2000)).height, 40)
    }

    func test_aHundredTopics_drawWithoutFallingOver() throws {
        let many = (0..<100).map { [UltraMapSpan(startSec: Double($0) * 100, endSec: Double($0) * 100 + 50)] }
        let view = try map(.topics, live: .topic(index: 40, playheadSec: 4020), topics: many)
        XCTAssertNotNil(pixels(view, width: 320))
    }

    // MARK: - The section and the live host (task 7)

    private static let topicModels: [UltraTopic] = topics.enumerated().map { index, spans in
        UltraTopic(id: "ultra-topic:\(index)", title: "Topic \(index)",
                   summary: nil, parts: spans.map { UltraPart(startSec: Int($0.startSec), endSec: Int($0.endSec)) }, totalSec: nil, played: false)
    }
    private static let momentModels: [UltraMoment] = moments.enumerated().map { index, span in
        UltraMoment(id: "ultra-moment:\(index)", startSec: Int(span.startSec), endSec: Int(span.endSec), title: "Moment \(index)",
                    quote: nil, topicId: nil, played: false)
    }

    private func result(measured: Int?) -> UltraEpisodeState {
        UltraEpisodeState(guid: "g", enclosureUrl: nil, state: .ready, stage: nil, delayed: nil, estimatedCredits: nil,
                          reason: nil, generation: nil, language: nil, measuredDurationSec: measured, contentLength: nil,
                          summary: nil, keyPoints: nil, moments: nil, transcriptUrl: nil, chaptersUrl: nil,
                          charged: nil, cacheHit: nil)
    }

    private func section(measured: Int?, episodeLength: Int?, rows: UltraMapRows = .all) -> UltraEpisodeMapSection {
        UltraEpisodeMapSection(episode: Episode(guid: "g", title: "An episode", durationSeconds: episodeLength),
                               result: result(measured: measured), topics: Self.topicModels, moments: Self.momentModels, rows: rows)
    }

    /// The mount's own render path: the section, at rest (no run player in the environment), draws the map from the result and the
    /// episode, falls back to the episode's own length when Ultra measured none, and draws nothing where no length is known.
    func test_theSection_drawsTheMapAtRest_fromTheMeasuredOrTheEpisodesLength_andNothingWithoutOne() throws {
        let lane = UltraEpisodeMapPalette.lane(dark: false)
        for (name, view) in [("measured", section(measured: 10888, episodeLength: nil)),
                             ("episode's length", section(measured: nil, episodeLength: 10888)),
                             ("measured wins", section(measured: 10888, episodeLength: 60))] {
            let rendered = try XCTUnwrap(pixels(view, width: 320, scheme: .light), name)
            XCTAssertTrue(contains(lane, in: rendered), "\(name): the section drew no lane")
        }
        // The lane fill alone cannot tell the lengths apart (any length paints the lanes), so compare pictures: with both lengths known
        // the measured one draws, so the map is the measured-only map and not the 60 s map.
        let measuredOnly = try XCTUnwrap(pixels(section(measured: 10888, episodeLength: nil), width: 320, scheme: .light))
        let measuredWins = try XCTUnwrap(pixels(section(measured: 10888, episodeLength: 60), width: 320, scheme: .light))
        let episodeOnly = try XCTUnwrap(pixels(section(measured: nil, episodeLength: 60), width: 320, scheme: .light))
        XCTAssertEqual(measuredWins, measuredOnly, "Ultra's measured length is the one that draws")
        XCTAssertNotEqual(measuredWins, episodeOnly, "and the episode's own length is only the fallback")
        for rows: UltraMapRows in [.topics, .moments] {
            XCTAssertNotNil(pixels(section(measured: 10888, episodeLength: nil, rows: rows), width: 320), "\(rows)")
        }
        let none = UIHostingController(rootView: section(measured: nil, episodeLength: nil))
            .sizeThatFits(in: CGSize(width: 320, height: 2000))
        XCTAssertEqual(none.height, 0, "no length is known: no map is drawn")
    }

    /// I-1: the results view re-initialises the section on every tick of a playing episode (the sheet re-renders then). `.equatable()`
    /// makes SwiftUI skip its body unless a data input changed, so the text it composes is not rebuilt per tick. Every input that the body
    /// reads from outside counts: the episode (by identity), the result, the topics, the moments and the rows.
    func test_theSection_isEqualOnlyWhenItsDataInputsAre() {
        let episode = Episode(guid: "g", title: "An episode", durationSeconds: 100)
        func make(_ episode: Episode, measured: Int? = 10888, topics: [UltraTopic] = UltraEpisodeMapRenderTests.topicModels,
                  moments: [UltraMoment] = UltraEpisodeMapRenderTests.momentModels, rows: UltraMapRows = .all) -> UltraEpisodeMapSection {
            UltraEpisodeMapSection(episode: episode, result: result(measured: measured), topics: topics, moments: moments, rows: rows)
        }
        XCTAssertEqual(make(episode), make(episode), "the same inputs, rebuilt, are equal: this is the per-tick case")
        let changed: [(String, UltraEpisodeMapSection)] = [
            ("another episode", make(Episode(guid: "g", title: "An episode", durationSeconds: 100))),
            ("another result", make(episode, measured: 10889)),
            ("fewer topics", make(episode, topics: Array(Self.topicModels.dropLast()))),
            ("fewer moments", make(episode, moments: Array(Self.momentModels.dropLast()))),
            ("another tab", make(episode, rows: .topics)),
        ]
        for (name, other) in changed {
            XCTAssertNotEqual(make(episode), other, "\(name) must redraw the map")
        }
    }

    /// The live host's render path: the same map, lit from the player's position. A topic run at the player's rest position lights
    /// its lane at the part's start, so the picture differs from the map at rest.
    func test_theLiveHost_drawsALitMap_fromARunAndThePlayersPosition() throws {
        let summary = try XCTUnwrap(UltraEpisodeMap.summary(rows: .all, topics: Self.topics, moments: Self.moments, length: Self.length))
        let text = UltraEpisodeMapText(summary: summary, rows: .all, chapterStarts: Self.chapters, locale: Locale(identifier: "en_US"))
        let suite = "UltraEpisodeMapRender.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = PlayerManager(audioManager: AudioManager(queueDefaults: defaults))
        let run = UltraMapRun(clipId: Self.topicModels[1].id, origin: .screen, isJumping: false, partIndex: 0,
                              parts: Self.topicModels[1].parts)
        let host = UltraEpisodeMapLiveHost(
            rows: .all, summary: summary, topicSpans: Self.topics, momentSpans: Self.moments, chapterStarts: Self.chapters,
            topicIds: Self.topicModels.map(\.id), momentIds: Self.momentModels.map(\.id), run: run, text: text)
        let lit = try XCTUnwrap(pixels(host.environment(player), width: 320))
        let rest = try XCTUnwrap(pixels(try map(.all, live: .rest), width: 320))
        XCTAssertEqual(lit.count, rest.count)
        XCTAssertNotEqual(lit, rest, "the live host drew the map at rest for a run that lights a topic")
    }

    // MARK: - The episode strip (plan 5, task 9)

    private func stripModel(kind: UltraRun.Kind = .topic, spans: [UltraMapSpan] = UltraEpisodeMapRenderTests.topics[0],
                            length: Double = UltraEpisodeMapRenderTests.length, position: Double = 2400, runSec: Double = 354) -> UltraStripModel {
        UltraStripModel(kind: kind, spans: spans, lengthSec: length, positionSec: position, runSec: runSec)
    }

    /// The strip's fixed colours (plate, topic piece, playhead) are in the render, and a blank strip fails the same probes: a strip
    /// whose canvas draws nothing still has its plate and its text, so only the pieces and the playhead tell.
    func test_theStrip_laysOut_andPaintsItsPlateItsPiecesAndItsPlayhead() throws {
        let view = UltraEpisodeStrip(model: stripModel())
        let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 320, height: 2000))
        XCTAssertEqual(size.width, 320, accuracy: 1, "the plate takes the width it is given")
        XCTAssertGreaterThan(size.height, 24, "a label line over a track is taller than its padding")
        let drawn = try XCTUnwrap(pixels(view, width: 320, scheme: .light))
        let strip = UltraEpisodeMapPalette.Strip.self
        for (name, hex) in [("the plate", strip.plate), ("a heard topic piece", strip.topic), ("the playhead", strip.playhead)] {
            XCTAssertTrue(contains(hex, in: drawn), "\(name) (0x\(String(hex, radix: 16))) is nowhere in the render")
        }
        XCTAssertFalse(contains(0xFF00FF, in: drawn), "magenta is not in the strip")
        // The probes can fail: no spans, no topic piece. Nothing heard yet, the pieces are at 0.45 and not the palette's blue.
        let blank = try XCTUnwrap(pixels(UltraEpisodeStrip(model: stripModel(spans: [])), width: 320, scheme: .light))
        XCTAssertFalse(contains(strip.topic, in: blank), "a strip with no spans paints no topic colour")
        let unheard = try XCTUnwrap(pixels(UltraEpisodeStrip(model: stripModel(position: 0)), width: 320, scheme: .light))
        XCTAssertFalse(contains(strip.topic, in: unheard), "unheard pieces are drawn at 0.45, not at the full colour")
        XCTAssertNotEqual(drawn, unheard, "the playhead and the heard cut move with the position")
    }

    func test_aMomentStrip_paintsTheMomentColour_notTheTopics() throws {
        let moment = stripModel(kind: .moment, spans: [UltraMapSpan(startSec: 2864, endSec: 2901)], position: 2880, runSec: 37)
        let drawn = try XCTUnwrap(pixels(UltraEpisodeStrip(model: moment), width: 320, scheme: .light))
        XCTAssertTrue(contains(UltraEpisodeMapPalette.Strip.moment, in: drawn), "the heard part of a moment is the moment colour")
        XCTAssertFalse(contains(UltraEpisodeMapPalette.Strip.topic, in: drawn), "and not the topic's blue")
    }

    /// The strip's colours are fixed, so the two appearances draw the same pixels.
    func test_theStrip_isTheSameInLightAndDark() throws {
        let view = UltraEpisodeStrip(model: stripModel())
        let light = try XCTUnwrap(pixels(view, width: 320, scheme: .light))
        let dark = try XCTUnwrap(pixels(view, width: 320, scheme: .dark))
        XCTAssertEqual(light, dark)
    }

    /// Final review P5-9(1) and M-3: the strip's label line is skipped while its words cannot change, so `==` is the whole of its R-04
    /// mechanism. The words come through whole seconds, so a sub-second change (a refining stream duration) is equal; a change in the kind,
    /// the part count, or a whole second of either length is not.
    func test_theStripLabelLine_isEqualExactlyWhenItsWordsCannotChange() {
        func line(_ kind: UltraRun.Kind = .topic, parts: Int = 3, run: Double = 360.2, length: Double = 10_860.4) -> UltraStripLabelLine {
            UltraStripLabelLine(kind: kind, partCount: parts, runSec: run, lengthSec: length)
        }
        let rows: [(String, UltraStripLabelLine, Bool)] = [
            ("the same inputs", line(), true),
            ("a sub-second change of the run", line(run: 360.9), true),
            ("a sub-second change of the length", line(length: 10_860.99), true),
            ("another kind", line(.moment), false),
            ("another part count", line(parts: 4), false),
            ("a whole second of the run", line(run: 361.2), false),
            ("a whole second of the length", line(length: 10_861.4), false),
        ]
        for (name, other, equal) in rows {
            XCTAssertEqual(line() == other, equal, name)
        }
    }

    func test_theStrip_survivesAZeroWidthFrame_aHugeLength_andHostileValues() throws {
        let view = UltraEpisodeStrip(model: stripModel())
        let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 0, height: 2000))
        XCTAssertTrue(size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0, "\(size)")
        _ = pixels(view, width: 0)
        _ = pixels(view, width: 1)
        let hostile: [UltraStripModel] = [
            stripModel(length: 3_600_000_000, position: .infinity, runSec: 1e300),
            stripModel(length: 0, position: .nan, runSec: .nan),
            stripModel(length: .nan, position: -5),
            stripModel(length: 100, position: 5000),
            stripModel(spans: [UltraMapSpan(startSec: -10, endSec: .infinity), UltraMapSpan(startSec: 5, endSec: 5)]),
        ]
        for model in hostile {
            XCTAssertNotNil(pixels(UltraEpisodeStrip(model: model), width: 320), "\(model)")
        }
    }
}
