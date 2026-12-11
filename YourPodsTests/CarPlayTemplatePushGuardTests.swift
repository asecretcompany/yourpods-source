import XCTest
#if canImport(CarPlay)
import CarPlay
#endif
@testable import YourPods

#if canImport(CarPlay)

/// Two guards for one crash class: the uncaught `NSException` CarPlay raises out of
/// `-[CPInterfaceController _handleCompletion:withSuccess:error:]`.
///
/// **The mechanism.** Every template operation on `CPInterfaceController` takes a
/// completion handler. When the operation *fails* and the caller passed `nil`,
/// CarPlay has nobody to hand the `NSError` to, so it raises instead — and an
/// uncaught ObjC exception is a `SIGABRT`, not a logged error. `CarPlayService`
/// passed `completion: nil` at all five of its call sites, so every possible
/// template failure was an unconditional crash. That is the opposite of the house
/// rule ("Log and continue — never crash").
///
/// **The likeliest failure being swallowed.** `CPNowPlayingTemplate.shared` is a
/// singleton, and it was pushed from three places — two of them from inside an
/// unguarded `DispatchQueue.main.asyncAfter(deadline: .now() + 0.3)`. Two taps
/// inside that 0.3s window queue two pushes of the *same* template object, and the
/// second one is pushing a template already in the navigation hierarchy, which
/// CarPlay rejects. `suppressUpdates` guards the content refresh, not the push.
///
/// **Scope, stated so a green run is not over-read.** The structural guard is
/// line-based: it sees a template operation and its `completion:` argument only
/// when they are written on one line, which is true of every current call site. It
/// would not catch an operation split across lines, and it says nothing about
/// whether the handler that *is* passed does anything sensible — only that the
/// failure is delivered somewhere instead of raising.
@MainActor
final class CarPlayTemplatePushGuardTests: XCTestCase {

    // MARK: - The falsifying test

    /// Pushing the Now Playing singleton when it is already in the stack is the
    /// crash. The decision has to key on the *whole* stack, not just its top: a
    /// user who tapped an episode (pushing Now Playing) and then drilled into a
    /// podcast has Now Playing buried, and pushing it again is still illegal.
    func test_shouldPushNowPlaying_onlyWhenTheSingletonIsNotAlreadyInTheStack() {
        let podcasts = CPListTemplate(title: "Podcasts", sections: [])
        let recent = CPListTemplate(title: "Recent", sections: [])
        let nowPlaying = CPNowPlayingTemplate.shared

        let cases: [(stack: [CPTemplate], expected: Bool, label: String)] = [
            ([], true, "empty stack — nothing to collide with"),
            ([podcasts], true, "one unrelated template"),
            ([podcasts, recent], true, "two unrelated templates"),
            ([nowPlaying], false, "Now Playing is the only template"),
            ([podcasts, nowPlaying], false, "Now Playing on top — the double-tap case"),
            ([nowPlaying, podcasts], false, "EDGE: Now Playing buried below the top"),
            ([podcasts, nowPlaying, recent], false, "EDGE: Now Playing in the middle"),
        ]

        for c in cases {
            XCTAssertEqual(
                CarPlayService.shouldPushNowPlaying(onto: c.stack), c.expected,
                "shouldPushNowPlaying(onto:) wrong for \(c.label)")
        }
    }

    // MARK: - Structural guard

    /// No template operation may pass `completion: nil`, and none may omit the
    /// completion argument entirely (the deprecated two-argument overloads have the
    /// same raise-on-failure behaviour).
    func test_noCarPlayTemplateOperationSwallowsItsCompletionHandler() throws {
        let source = try String(contentsOf: Self.carPlayServiceURL(), encoding: .utf8)
        let offenders = Self.templateOperationsMissingACompletionHandler(in: source)

        XCTAssertTrue(
            offenders.isEmpty,
            """
            CarPlay template operations must pass a real completion handler — a nil \
            handler turns any failure into an uncaught NSException (SIGABRT). Offending \
            lines in CarPlayService.swift:
            \(offenders.map { "  \($0.line): \($0.text.trimmingCharacters(in: .whitespaces))" }
                .joined(separator: "\n"))
            """)
    }

    // MARK: - Scanner

    static func carPlayServiceURL() -> URL {
        var root = URL(fileURLWithPath: #filePath)  // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()              // …/YourPodsTests
        root.deleteLastPathComponent()              // repo root
        return root.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift")
    }

    /// Template-stack mutations. Each of these raises rather than reporting when it
    /// fails with no completion handler attached.
    private static let operations = [
        "pushTemplate", "setRootTemplate", "presentTemplate", "popTemplate",
        "popToRootTemplate", "popToTemplate", "dismissTemplate",
    ]

    static func templateOperationsMissingACompletionHandler(
        in contents: String
    ) -> [(line: Int, text: String)] {
        var out: [(Int, String)] = []
        for (index, line) in contents.components(separatedBy: "\n").enumerated() {
            // Only call sites: skip prose, and skip the funnel's own declaration.
            let code = line.components(separatedBy: "//").first ?? line
            guard operations.contains(where: { code.contains("\($0)(") }) else { continue }
            if code.contains("completion: nil") || !code.contains("completion:") {
                out.append((index + 1, line))
            }
        }
        return out
    }
}

#endif
