import XCTest
@testable import YourPods

/// The pure model behind the "Get started" checklist: which steps an audience gets, in which order, whether each is done,
/// what the card offers for it, and which audience and sync mode a profile resolves to. No UI, no persistence.
final class GetStartedStepsTests: XCTestCase {

    private let allAudiences: [GetStartedAudience] = [.vault, .ownServer, .yourPodsSync, .pro, .ultra]

    private func plan(_ audience: GetStartedAudience,
                      facts: GetStartedFacts = GetStartedFacts(),
                      ticks: Set<GetStartedStepID> = []) -> GetStartedPlan {
        GetStartedSteps.plan(audience: audience, facts: facts, handTicks: ticks)
    }

    private func step(_ id: GetStartedStepID, in plan: GetStartedPlan,
                      file: StaticString = #filePath, line: UInt = #line) throws -> GetStartedStep {
        try XCTUnwrap(plan.steps.first { $0.id == id }, "no \(id) step in \(plan.steps.map(\.id))", file: file, line: line)
    }

    // MARK: - Order

    func test_stepOrder_perAudience() {
        let rows: [(audience: GetStartedAudience, order: [GetStartedStepID])] = [
            (.vault, [.addShows, .play, .everywhere, .ultraExample]),
            (.ownServer, [.addShows, .play, .everywhere, .ultraExample]),
            (.yourPodsSync, [.addShows, .play, .everywhere, .ultraExample]),
            (.pro, [.addShows, .play, .everywhere, .ultraExample]),
            (.ultra, [.ultraExample, .addShows, .ultraOwn, .everywhere]),
        ]
        for row in rows {
            XCTAssertEqual(plan(row.audience).steps.map(\.id), row.order, "\(row.audience)")
        }
    }

    // MARK: - The Ultra example step

    func test_ultraExample_routeAndOptional_perAudience() throws {
        let rows: [(audience: GetStartedAudience, hasShowcase: Bool, route: GetStartedExampleRoute, optional: Bool)] = [
            (.vault, true, .web, true), (.vault, false, .web, true),
            (.ownServer, true, .web, true), (.ownServer, false, .web, true),
            (.yourPodsSync, true, .web, true), (.yourPodsSync, false, .web, true),
            (.pro, true, .inApp, false), (.pro, false, .web, false),
            (.ultra, true, .inApp, false), (.ultra, false, .web, false),
        ]
        for row in rows {
            var facts = GetStartedFacts()
            facts.hasShowcaseExample = row.hasShowcase
            let example = try step(.ultraExample, in: plan(row.audience, facts: facts))
            let name = "\(row.audience), hasShowcaseExample \(row.hasShowcase)"
            XCTAssertEqual(example.exampleRoute, row.route, name)
            XCTAssertEqual(example.isOptional, row.optional, name)
        }
    }

    func test_exampleRoute_isOnlyOnTheUltraExampleStep() {
        for audience in allAudiences {
            let steps = plan(audience).steps
            XCTAssertFalse(steps.isEmpty, "\(audience) has steps")
            for step in steps where step.id != .ultraExample {
                XCTAssertNil(step.exampleRoute, "\(audience) \(step.id)")
            }
        }
    }

    // MARK: - Done rules

    func test_doneRules() throws {
        func facts(_ edit: (inout GetStartedFacts) -> Void) -> GetStartedFacts {
            var f = GetStartedFacts()
            edit(&f)
            return f
        }
        let rows: [(name: String, audience: GetStartedAudience, facts: GetStartedFacts, id: GetStartedStepID, done: Bool)] = [
            ("addShows: follows a show", .vault, facts { $0.followsAnyShow = true }, .addShows, true),
            ("addShows: follows nothing", .vault, facts { _ in }, .addShows, false),
            ("addShows on ultra", .ultra, facts { $0.followsAnyShow = true }, .addShows, true),
            ("play: has played", .vault, facts { $0.hasEverPlayed = true }, .play, true),
            ("play: has not played (false)", .vault, facts { $0.hasEverPlayed = false }, .play, false),
            ("play: check has not answered (nil)", .vault, facts { $0.hasEverPlayed = nil }, .play, false),
            ("everywhere: saw it", .vault, facts { $0.sawEverywhere = true }, .everywhere, true),
            ("everywhere: has not seen it", .vault, facts { _ in }, .everywhere, false),
            ("everywhere on ultra", .ultra, facts { $0.sawEverywhere = true }, .everywhere, true),
            ("ultraExample: saw it (vault, optional)", .vault, facts { $0.sawExample = true }, .ultraExample, true),
            ("ultraExample: saw it (pro)", .pro, facts { $0.sawExample = true }, .ultraExample, true),
            ("ultraExample: saw it (ultra)", .ultra, facts { $0.sawExample = true }, .ultraExample, true),
            ("ultraExample: has not seen it (pro)", .pro, facts { _ in }, .ultraExample, false),
            ("ultraExample: pro using Ultra on a show is not enough", .pro,
             facts { $0.ultraListsLoaded = true; $0.usesUltraOnAShow = true }, .ultraExample, false),
            ("ultraExample: ultra done by using Ultra on a show, sawExample false", .ultra,
             facts { $0.ultraListsLoaded = true; $0.usesUltraOnAShow = true }, .ultraExample, true),
            ("ultraExample: ultra, lists not loaded, uses Ultra", .ultra,
             facts { $0.ultraListsLoaded = false; $0.usesUltraOnAShow = true }, .ultraExample, false),
            ("ultraOwn: lists loaded and uses Ultra on a show", .ultra,
             facts { $0.ultraListsLoaded = true; $0.usesUltraOnAShow = true }, .ultraOwn, true),
            ("ultraOwn: lists not loaded yet, uses Ultra", .ultra,
             facts { $0.ultraListsLoaded = false; $0.usesUltraOnAShow = true }, .ultraOwn, false),
            ("ultraOwn: lists loaded, uses Ultra on no show", .ultra,
             facts { $0.ultraListsLoaded = true; $0.usesUltraOnAShow = false }, .ultraOwn, false),
            ("ultraOwn: saw the example does not finish it", .ultra, facts { $0.sawExample = true }, .ultraOwn, false),
        ]
        for row in rows {
            let s = try step(row.id, in: plan(row.audience, facts: row.facts))
            XCTAssertEqual(s.isDoneByFact, row.done, row.name)
            XCTAssertEqual(s.isDone, row.done, row.name)
        }
    }

    // MARK: - Optional step

    func test_optionalStep_isNeverNext_andNotCounted() throws {
        let fresh = plan(.vault)
        XCTAssertEqual(fresh.next, .addShows)
        XCTAssertEqual(fresh.totalCount, 3)
        XCTAssertEqual(fresh.doneCount, 0)
        XCTAssertFalse(fresh.isComplete)

        var facts = GetStartedFacts()
        facts.followsAnyShow = true
        facts.hasEverPlayed = true
        facts.sawEverywhere = true
        let finished = plan(.vault, facts: facts)
        XCTAssertTrue(finished.isComplete)
        XCTAssertNil(finished.next)
        XCTAssertEqual(finished.doneCount, 3)
        XCTAssertEqual(finished.totalCount, 3)
        XCTAssertFalse(try step(.ultraExample, in: finished).isDone, "the optional step is still open")
    }

    /// The rows the card draws. Until every counted step is done, all of them. Then "You're set" with Hide, and the optional Ultra
    /// row stays under it, done or not: a listener who finishes the three steps would otherwise never meet Ultra (its link
    /// is always visible). An audience with no optional step has no rows under "You're set".
    func test_rows_untilComplete_everyStep_thenOnlyTheOptionalOne() throws {
        var done = GetStartedFacts()
        done.followsAnyShow = true
        done.hasEverPlayed = true
        done.sawEverywhere = true
        var doneAndSaw = done
        doneAndSaw.sawExample = true
        let table: [(name: String, plan: GetStartedPlan, expected: [GetStartedStepID])] = [
            ("vault, fresh", plan(.vault), [.addShows, .play, .everywhere, .ultraExample]),
            ("vault, complete", plan(.vault, facts: done), [.ultraExample]),
            ("vault, complete, the example seen too", plan(.vault, facts: doneAndSaw), [.ultraExample]),
            ("own server, complete", plan(.ownServer, facts: done), [.ultraExample]),
            ("YourPods Sync, complete", plan(.yourPodsSync, facts: done), [.ultraExample]),
            ("Pro, complete: the example counts there, so nothing is optional", plan(.pro, facts: doneAndSaw), []),
        ]
        for row in table {
            XCTAssertEqual(GetStartedSteps.rows(in: row.plan).map(\.id), row.expected, row.name)
        }
        // Under "You're set" a not-done optional row still shows its body and button.
        let optional = try XCTUnwrap(GetStartedSteps.rows(in: plan(.vault, facts: done)).first)
        XCTAssertTrue(GetStartedSteps.showsDetail(optional, next: plan(.vault, facts: done).next))
    }

    /// The card draws `GetStartedSteps.rows`: under "You're set" too, not one line alone.
    func test_theFinishedCard_drawsTheOptionalRowUnderYoureSet() throws {
        let path = "YourPods/YourPods/Views/Home/GetStartedCard.swift"
        let raw = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        let card = String(SourceScanning.prepared(raw)).filter { !$0.isWhitespace }
        let complete = try XCTUnwrap(card.range(of: "ifchecklist.plan.isComplete{allSetLine"), "the finished card starts with You're set")
        let rest = card[complete.upperBound...]
        let rows = try XCTUnwrap(rest.range(of: "ForEach(GetStartedSteps.rows(in:checklist.plan),id:\\.id)"),
                                 "and draws the plan's rows after it")
        let elseAt = try XCTUnwrap(rest.range(of: "}else{"))
        XCTAssertLessThan(rows.lowerBound, elseAt.lowerBound, "inside the finished branch")
    }

    func test_optionalStep_whenDone_doesNotRaiseTheCount() throws {
        var facts = GetStartedFacts()
        facts.sawExample = true
        let p = plan(.vault, facts: facts)
        XCTAssertTrue(try step(.ultraExample, in: p).isDone)
        XCTAssertEqual(p.doneCount, 0)
        XCTAssertEqual(p.totalCount, 3)
        XCTAssertEqual(p.next, .addShows)
    }

    func test_proAndUltraCountTheExampleStep() {
        XCTAssertEqual(plan(.pro).totalCount, 4)
        XCTAssertEqual(plan(.ultra).totalCount, 4)
        XCTAssertEqual(plan(.ultra).next, .ultraExample)
    }

    // MARK: - Hand ticks

    func test_handTick_marksDone_andCounts() throws {
        let p = plan(.vault, ticks: [.play])
        let play = try step(.play, in: p)
        XCTAssertTrue(play.isDone)
        XCTAssertFalse(play.isDoneByFact, "a hand tick is not a fact: its circle stays a button")
        XCTAssertEqual(p.doneCount, 1)
        XCTAssertEqual(p.next, .addShows, "next is the first not-done step, not the one after the tick")

        let ahead = plan(.vault, ticks: [.addShows])
        XCTAssertEqual(ahead.next, .play)
        XCTAssertEqual(ahead.doneCount, 1)
    }

    func test_handTick_onTheOptionalStep_marksItDone_butIsNotCounted() throws {
        let p = plan(.vault, ticks: [.ultraExample])
        XCTAssertTrue(try step(.ultraExample, in: p).isDone)
        XCTAssertEqual(p.doneCount, 0)
        XCTAssertEqual(p.totalCount, 3)
    }

    func test_handTick_onAFactDoneStep_leavesItFactDone() throws {
        var facts = GetStartedFacts()
        facts.followsAnyShow = true
        let p = plan(.vault, facts: facts, ticks: [.addShows])
        let addShows = try step(.addShows, in: p)
        XCTAssertTrue(addShows.isDone)
        XCTAssertTrue(addShows.isDoneByFact)
        XCTAssertEqual(p.doneCount, 1, "counted once, not twice")
    }

    /// Review Focus 1: the audience changes while the card is on screen.
    func test_audienceChange_recomputes_andKeepsHandTicksById() throws {
        let ticks: Set<GetStartedStepID> = [.everywhere, .ultraOwn]

        let vault = plan(.vault, ticks: ticks)
        XCTAssertEqual(vault.doneCount, 1, "ultraOwn is not a vault step, so its tick is ignored, not counted")
        XCTAssertNil(vault.steps.first { $0.id == .ultraOwn })
        XCTAssertTrue(try step(.everywhere, in: vault).isDone)

        let ultra = plan(.ultra, ticks: ticks)
        XCTAssertTrue(try step(.ultraOwn, in: ultra).isDone)
        XCTAssertTrue(try step(.everywhere, in: ultra).isDone)
        XCTAssertEqual(ultra.doneCount, 2)

        let backToVault = plan(.vault, ticks: ticks)
        XCTAssertEqual(backToVault, vault, "the same ticks give the same list again")
    }

    /// Review Focus 2: subscriptions arrive one by one during an import.
    func test_followsArrivingDuringImport_flipsAddShowsOnce_withoutReordering() throws {
        var facts = GetStartedFacts()
        let before = plan(.vault, facts: facts)
        facts.followsAnyShow = true
        let after = plan(.vault, facts: facts)

        XCTAssertEqual(before.steps.map(\.id), after.steps.map(\.id), "the order never shuffles")
        XCTAssertEqual(before.next, .addShows)
        XCTAssertEqual(after.next, .play)
        XCTAssertFalse(try step(.addShows, in: before).isDone)
        XCTAssertTrue(try step(.addShows, in: after).isDone)
        for id in [GetStartedStepID.play, .everywhere, .ultraExample] {
            XCTAssertEqual(try step(id, in: before), try step(id, in: after), "\(id) is untouched")
        }
        XCTAssertEqual(after.doneCount, before.doneCount + 1)
    }

    /// Review Focus 4: Pro offline, or the server names no showcase.
    func test_proWithoutShowcaseList_fallsBackToCountedWebStep_thenInAppWhenListArrives() throws {
        var facts = GetStartedFacts()
        facts.sawExample = true
        facts.hasShowcaseExample = false
        let offline = try step(.ultraExample, in: plan(.pro, facts: facts))
        XCTAssertEqual(offline.exampleRoute, .web)
        XCTAssertFalse(offline.isOptional)
        XCTAssertTrue(offline.isDone)

        facts.hasShowcaseExample = true
        let online = try step(.ultraExample, in: plan(.pro, facts: facts))
        XCTAssertEqual(online.exampleRoute, .inApp)
        XCTAssertFalse(online.isOptional)
        XCTAssertTrue(online.isDone, "a sawExample already earned is not lost")
    }

    // MARK: - Actions and detail

    func test_actions_perStep() throws {
        var withShowcase = GetStartedFacts()
        withShowcase.hasShowcaseExample = true
        let rows: [(name: String, audience: GetStartedAudience, facts: GetStartedFacts, id: GetStartedStepID, actions: [GetStartedAction])] = [
            ("addShows", .vault, GetStartedFacts(), .addShows, [.findPodcasts, .importFromAnotherApp]),
            ("play", .vault, GetStartedFacts(), .play, [.openLibrary]),
            ("everywhere", .vault, GetStartedFacts(), .everywhere, [.seeHow]),
            ("ultraExample on the web (vault)", .vault, withShowcase, .ultraExample, [.openUltraExampleOnWeb]),
            ("ultraExample on the web (pro, no showcase list)", .pro, GetStartedFacts(), .ultraExample, [.openUltraExampleOnWeb]),
            ("ultraExample in the app (pro)", .pro, withShowcase, .ultraExample, [.seeExampleInApp]),
            ("ultraExample in the app (ultra)", .ultra, withShowcase, .ultraExample, [.seeExampleInApp]),
            ("ultraOwn", .ultra, GetStartedFacts(), .ultraOwn, [.openUltra]),
        ]
        for row in rows {
            let s = try step(row.id, in: plan(row.audience, facts: row.facts))
            XCTAssertEqual(GetStartedSteps.actions(for: s), row.actions, row.name)
        }
    }

    func test_showsDetail() {
        func step(_ id: GetStartedStepID, done: Bool = false, optional: Bool = false) -> GetStartedStep {
            GetStartedStep(id: id, isDone: done, isDoneByFact: done, isOptional: optional, exampleRoute: nil)
        }
        let rows: [(name: String, step: GetStartedStep, next: GetStartedStepID?, shows: Bool)] = [
            ("the next step", step(.addShows), .addShows, true),
            ("a not-done step that is not next", step(.everywhere), .addShows, false),
            ("a done step", step(.addShows, done: true), .play, false),
            ("an optional step that is not done", step(.ultraExample, optional: true), .addShows, true),
            ("an optional step that is not done, nothing next", step(.ultraExample, optional: true), nil, true),
            ("an optional step that is done", step(.ultraExample, done: true, optional: true), .addShows, false),
            ("a not-done step, nothing next", step(.play), nil, false),
        ]
        for row in rows {
            XCTAssertEqual(GetStartedSteps.showsDetail(row.step, next: row.next), row.shows, row.name)
        }
    }

    // MARK: - Audience and sync mode

    /// The audience is read from the same inputs as the Settings account header, so the two cannot disagree about who is who.
    func test_audience_resolve_isParallelToTheAccountHeader() {
        let rows: [(profile: ProfileType?, isLocal: Bool, isPro: Bool, audience: GetStartedAudience, headerTitle: String?)] = [
            (.gpodder, true, false, .vault, "Vault Mode"),
            (.yourpodsPro, false, true, .pro, "YourPods Pro"),
            (.yourpodsPro, false, false, .yourPodsSync, "YourPods Free Sync"),
            (.gpodder, false, false, .ownServer, "gPodder Sync"),
            (.gpodderNet, false, true, .ownServer, "gPodder Sync"),
            (nil, false, false, .vault, nil),
        ]
        for row in rows {
            for isUltra in [false, true] {
                let name = "profile \(String(describing: row.profile)), isLocal \(row.isLocal), isPro \(row.isPro), isUltra \(isUltra)"
                let audience = GetStartedAudience.resolve(profileType: row.profile, isLocal: row.isLocal,
                                                          isPro: row.isPro, isUltra: isUltra)
                XCTAssertEqual(audience, isUltra ? .ultra : row.audience, name)
                if let expectedTitle = row.headerTitle {
                    let header = SettingsAccountHeader.resolve(profileType: row.profile, isLocal: row.isLocal,
                                                               isPro: row.isPro, isUltra: isUltra)
                    XCTAssertEqual(String(localized: header.title), expectedTitle, name)
                }
            }
        }
    }

    func test_syncMode_resolve() {
        let rows: [(profile: ProfileType?, isLocal: Bool, mode: GetStartedSyncMode)] = [
            (.gpodder, true, .vault),
            (.gpodderNet, true, .vault),
            (.yourpodsPro, true, .vault),
            (nil, true, .vault),
            (nil, false, .vault),
            (.gpodder, false, .ownServer),
            (.gpodderNet, false, .ownServer),
            (.yourpodsPro, false, .yourPods),
        ]
        for row in rows {
            XCTAssertEqual(GetStartedSyncMode.resolve(profileType: row.profile, isLocal: row.isLocal), row.mode,
                           "profile \(String(describing: row.profile)), isLocal \(row.isLocal)")
        }
    }

    // MARK: - Links

    func test_links_areTheApprovedConstants() {
        XCTAssertEqual(GetStartedLinks.ultraExample?.absoluteString, "https://share.yourpods.app/s/fZN9sx6923")
        XCTAssertEqual(GetStartedLinks.appStore?.absoluteString, "https://apps.apple.com/app/id6757721236")
        XCTAssertFalse(GetStartedLinks.macIsOnTheAppStore, "the Mac build is not live on the listing yet")
    }
}
