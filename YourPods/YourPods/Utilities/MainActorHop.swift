import Foundation

/// Runs `body` on the main actor, and never traps.
///
/// In Swift 6 mode a closure that inherits main-actor isolation is checked at runtime
/// (SE-0423): if an Objective-C framework calls it off the main thread, the app traps.
/// Blocks that frameworks don't annotate `NS_SWIFT_SENDABLE` — `MPRemoteCommand`
/// handlers are the live case — must be
/// registered as `@Sendable` closures (no isolation, no check) that call this.
///
/// - On the main thread, `body` runs synchronously: ordering and timing are exactly
///   what they were before Swift 6.
/// - Off it, `body` is enqueued on the main queue. That's FIFO, so rapid commands made
///   off main keep their order. An off-main call followed by an on-main call is not
///   ordered: the second runs synchronously, before the first's queued body.
func performOnMainActor(_ body: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread {
        // Guarded by the line above: the one sanctioned assumeIsolated.
        MainActor.assumeIsolated { body() }
    } else {
        DispatchQueue.main.async { body() }
    }
}
