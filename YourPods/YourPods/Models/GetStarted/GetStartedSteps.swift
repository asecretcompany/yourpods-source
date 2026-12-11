import Foundation

// MARK: - Step identity

/// The five steps the "Get started" checklist can show. Raw values are persisted as hand ticks (`getStartedHandTicks`),
/// so never rename or renumber one.
enum GetStartedStepID: String, Codable, CaseIterable, Sendable { case addShows, play, everywhere, ultraExample, ultraOwn }

// MARK: - Audience and sync mode

/// Who the checklist is adapted to. It is read from the same inputs as the Settings account header, so the two agree.
enum GetStartedAudience: Equatable, Sendable {
    case vault, ownServer, yourPodsSync, pro, ultra

    /// isLocal first; nil profile → vault; isUltra wins over everything.
    static func resolve(profileType: ProfileType?, isLocal: Bool, isPro: Bool, isUltra: Bool) -> GetStartedAudience {
        if isUltra { return .ultra }
        if isLocal { return .vault }
        switch profileType {
        case .yourpodsPro: return isPro ? .pro : .yourPodsSync
        case .gpodder, .gpodderNet: return .ownServer
        case nil: return .vault
        }
    }
}

/// Where the listener's library syncs, for copy that names it.
enum GetStartedSyncMode: Equatable, Sendable {
    case vault, ownServer, yourPods

    /// isLocal first; nil profile → vault.
    static func resolve(profileType: ProfileType?, isLocal: Bool) -> GetStartedSyncMode {
        if isLocal { return .vault }
        switch profileType {
        case .yourpodsPro: return .yourPods
        case .gpodder, .gpodderNet: return .ownServer
        case nil: return .vault
        }
    }
}

// MARK: - Step values

/// Where the Ultra example opens: in the app, or on the web.
enum GetStartedExampleRoute: Equatable, Sendable { case inApp, web }

/// A button a step offers.
enum GetStartedAction: Equatable, Sendable {
    case findPodcasts, importFromAnotherApp, openLibrary, seeHow, seeExampleInApp, openUltraExampleOnWeb, openUltra
}

/// What the app knows about the listener right now. Every field defaults to "not yet".
struct GetStartedFacts: Equatable, Sendable {
    /// Subscribed to at least one show.
    var followsAnyShow = false
    /// nil: the one-time check hasn't answered (drawn as not done).
    var hasEverPlayed: Bool? = nil
    /// Opened the "listen everywhere" sheet (device-local mark).
    var sawEverywhere = false
    /// Opened the Ultra example (device-local mark).
    var sawExample = false
    /// `UltraStore.requestsLoaded && followsLoaded`.
    var ultraListsLoaded = false
    /// `!requests.isEmpty || !follows.isEmpty`.
    var usesUltraOnAShow = false
    /// `UltraStore.showcaseExample` names a podcast the listener follows (Ultra results draw only on library
    /// episodes, so the example opens in the app only then; `GetStartedExample.followedShowcase`).
    var hasShowcaseExample = false
}

/// One row of the checklist.
struct GetStartedStep: Equatable, Sendable {
    /// Which step this row is.
    let id: GetStartedStepID
    /// `isDoneByFact` or hand-ticked.
    let isDone: Bool
    /// Can't be un-ticked; its circle is not a button.
    let isDoneByFact: Bool
    /// A bonus step: never next, never counted.
    let isOptional: Bool
    /// `.ultraExample` only.
    let exampleRoute: GetStartedExampleRoute?
}

/// The checklist for one audience and one moment: its steps in order, what is next, and the count.
struct GetStartedPlan: Equatable, Sendable {
    /// The audience's steps, in display order.
    let steps: [GetStartedStep]
    /// First not-done, non-optional step.
    let next: GetStartedStepID?
    /// Non-optional steps that are done.
    let doneCount: Int
    /// Non-optional steps.
    let totalCount: Int
    /// Every counted step is done (an optional step never holds this back).
    var isComplete: Bool { doneCount == totalCount }
}

// MARK: - The rules

/// The checklist rules: which steps an audience gets, whether each is done, and what the card offers for it.
enum GetStartedSteps {

    /// The checklist for `audience`. A hand tick counts only for a step in the audience's list: a tick left over from
    /// another audience is ignored, and comes back if that audience does.
    static func plan(audience: GetStartedAudience, facts: GetStartedFacts, handTicks: Set<GetStartedStepID>) -> GetStartedPlan {
        let steps = order(for: audience).map { id -> GetStartedStep in
            let byFact = isDoneByFact(id, audience: audience, facts: facts)
            return GetStartedStep(id: id,
                                  isDone: byFact || handTicks.contains(id),
                                  isDoneByFact: byFact,
                                  isOptional: id == .ultraExample && !countsUltraExample(audience),
                                  exampleRoute: id == .ultraExample ? exampleRoute(audience: audience, facts: facts) : nil)
        }
        let counted = steps.filter { !$0.isOptional }
        return GetStartedPlan(steps: steps,
                              next: counted.first { !$0.isDone }?.id,
                              doneCount: counted.filter(\.isDone).count,
                              totalCount: counted.count)
    }

    /// The buttons a step offers.
    static func actions(for step: GetStartedStep) -> [GetStartedAction] {
        switch step.id {
        case .addShows: [.findPodcasts, .importFromAnotherApp]
        case .play: [.openLibrary]
        case .everywhere: [.seeHow]
        case .ultraExample: step.exampleRoute == .inApp ? [.seeExampleInApp] : [.openUltraExampleOnWeb]
        case .ultraOwn: [.openUltra]
        }
    }

    /// The rows the card draws: every step until each counted one is done; then only the optional step, under "You're set", done or
    /// not, since its link is always visible and nothing else on the card leads to it.
    static func rows(in plan: GetStartedPlan) -> [GetStartedStep] {
        plan.isComplete ? plan.steps.filter(\.isOptional) : plan.steps
    }

    /// Body and buttons show for `next`, and always for a not-done optional step.
    static func showsDetail(_ step: GetStartedStep, next: GetStartedStepID?) -> Bool {
        guard !step.isDone else { return false }
        return step.id == next || step.isOptional
    }

    // MARK: Private

    private static func order(for audience: GetStartedAudience) -> [GetStartedStepID] {
        switch audience {
        case .vault, .ownServer, .yourPodsSync, .pro: [.addShows, .play, .everywhere, .ultraExample]
        case .ultra: [.ultraExample, .addShows, .ultraOwn, .everywhere]
        }
    }

    /// The example is part of the count for Pro and Ultra; for everyone else it is a bonus.
    private static func countsUltraExample(_ audience: GetStartedAudience) -> Bool {
        audience == .pro || audience == .ultra
    }

    private static func exampleRoute(audience: GetStartedAudience, facts: GetStartedFacts) -> GetStartedExampleRoute {
        countsUltraExample(audience) && facts.hasShowcaseExample ? .inApp : .web
    }

    private static func isDoneByFact(_ id: GetStartedStepID, audience: GetStartedAudience, facts: GetStartedFacts) -> Bool {
        switch id {
        case .addShows: facts.followsAnyShow
        case .play: facts.hasEverPlayed == true
        case .everywhere: facts.sawEverywhere
        case .ultraExample: facts.sawExample || (audience == .ultra && usesUltraOnAShow(facts))
        case .ultraOwn: usesUltraOnAShow(facts)
        }
    }

    private static func usesUltraOnAShow(_ facts: GetStartedFacts) -> Bool {
        facts.ultraListsLoaded && facts.usesUltraOnAShow
    }
}
