import Foundation
@testable import YourPods

/// Holds the FIRST call that reaches it until the test calls `release()`; later calls pass straight through. A
/// continuation instead of a sleep: a test freezes a call mid-flight, pokes the flow, then lets the call finish.
@MainActor
final class SetupGate {
    private var used = false
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var heldCall: CheckedContinuation<Void, Never>?

    /// The fake calls this where the real service would take time.
    func pass() async {
        guard !used else { return }
        used = true
        arrived = true
        let waiters = arrivalWaiters
        arrivalWaiters = []
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { heldCall = $0 }
    }

    /// Returns once a call is being held (immediately if one already is).
    func waitUntilArrived() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    /// Lets the held call (and any later one) finish.
    func release() {
        released = true
        heldCall?.resume()
        heldCall = nil
    }
}

/// Scripted `SyncSetupServices`. Every call is logged in order.
@MainActor
final class FakeSyncSetupServices: SyncSetupServices {
    var syncUnlocked = false
    var proPurchaseAvailable = true
    var signInResult: AccountSignInOutcome = .failed("not scripted")
    var heldProofResult: AccountSignInOutcome = .failed("not scripted")
    var proResult: ProPurchaseOutcome = .failed("not scripted")
    var isSandboxBuild = false
    var ultraRouteResult: SetupUltraRoute = .unavailable(.notYet)
    var ultraResult: UltraSetupPurchaseOutcome = .failed("not scripted")
    /// What `ultraChoiceOffer(for:)` answers. Nil, the default, is today's flow: no choice is shown.
    var ultraChoiceOfferResult: UltraChoiceOffer? = nil
    var serverError: (any Error)?
    var accountError: (any Error)?
    /// Set a gate to freeze the first call of that kind until the test releases it.
    var signInGate: SetupGate?
    var sendHeldProofGate: SetupGate?
    var buyProGate: SetupGate?
    var buyUltraGate: SetupGate?
    var connectAccountGate: SetupGate?
    private(set) var calls: [String] = []
    /// The plan each `signIn` was given, in order (kept out of `calls`, which many tests compare whole).
    private(set) var signInPlans: [SetupPlan?] = []

    func connectServer(_ form: ServerForm, target: ConnectTarget) async throws {
        calls.append("connectServer(\(form.kind.rawValue), \(target))")
        if let serverError { throw serverError }
    }
    func signIn(_ intent: AccountIntent, email: String, password: String, plan: SetupPlan?) async -> AccountSignInOutcome {
        calls.append("signIn(\(intent), \(email))")
        signInPlans.append(plan)
        await signInGate?.pass()
        return signInResult
    }
    func sendHeldProof(_ account: AccountSession) async -> AccountSignInOutcome {
        calls.append("sendHeldProof(\(account.email))")
        await sendHeldProofGate?.pass()
        return heldProofResult
    }
    func buyPro(_ account: AccountSession) async -> ProPurchaseOutcome {
        calls.append("buyPro(\(account.email))")
        await buyProGate?.pass()
        return proResult
    }
    func ultraRoute(for account: AccountSession) async -> SetupUltraRoute {
        calls.append("ultraRoute(\(account.email))")
        return ultraRouteResult
    }
    /// Monthly is logged as it always was; the yearly plan is named.
    func buyUltra(_ account: AccountSession, plan: UltraPlan) async -> UltraSetupPurchaseOutcome {
        calls.append(plan == .yearly ? "buyUltra(\(account.email), yearly)" : "buyUltra(\(account.email))")
        await buyUltraGate?.pass()
        return ultraResult
    }
    func connectAccount(_ account: AccountSession, target: ConnectTarget) async throws {
        switch target {
        case .newProfile, .promote:
            calls.append("connectAccount(\(account.email), \(target))")
        case .ultraOnly(let acknowledged):
            calls.append("connectAccount(.ultraOnly(acknowledgedSyncUnlock: \(acknowledged)))")
        case .moveLibrary:
            calls.append("connectAccount(.moveLibrary)")
        }
        await connectAccountGate?.pass()
        if let accountError { throw accountError }
    }
    func ultraChoiceOffer(for account: AccountSession) -> UltraChoiceOffer? { ultraChoiceOfferResult }
    func discardHeldAccount() async { calls.append("discardHeldAccount") }
}

struct ScriptedSetupError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension AccountSession {
    static func fixture(_ email: String = "me@example.com", tier: String? = "sync", isPro: Bool = false) -> AccountSession {
        AccountSession(id: UUID(), email: email, tier: tier, isPro: isPro)
    }
}
