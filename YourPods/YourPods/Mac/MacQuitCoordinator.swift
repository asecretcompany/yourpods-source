// YourPods/YourPods/Mac/MacQuitCoordinator.swift
import Foundation
import os

/// Quit on the Mac. It runs the local saves, then gives the pushes that
/// `.background` makes up to `cap` before quitting. Local persistence completes before
/// the network deadline starts, so the cap never cuts off the queue's atomic write.
/// A Quit while playing ends this device's now-playing claim (C8).
@MainActor
struct MacQuitCoordinator {
    private static let logger = Logger(subsystem: "com.yourpods", category: "AppLifecycle")

    var save: @MainActor @Sendable () -> Void
    var push: @MainActor @Sendable () async -> Void
    var flushLocalState: @MainActor @Sendable () async -> Void = {}
    var cap: Duration = .seconds(2)
    /// Told why `run` replied, just before it does. The default logs the `⟦mac-lifecycle⟧
    /// quitReply` line the hands-on ⌘Q check reads; a test passes its own to see the reason.
    var onReply: @MainActor @Sendable (MacQuitReplyReason) -> Void = { reason in
        MacQuitCoordinator.logger.info("\(MacLifecycleLog.quitReplyLine(reason), privacy: .public)")
    }

    /// Runs the save now, then the push. Calls `reply` exactly once: when the push
    /// finishes or when the cap passes, whichever comes first.
    func run(reply: @escaping @MainActor @Sendable () -> Void) {
        save()
        let once = ReplyOnce(reply, onReply: onReply)
        let push = push
        let flushLocalState = flushLocalState
        let cap = cap
        Task { @MainActor in
            await flushLocalState()
            Task { @MainActor in
                await push()
                once.fire(.pushFinished)
            }
            Task { @MainActor in
                try? await Task.sleep(for: cap)
                once.fire(.cap)
            }
        }
    }

    /// The live coordinator, over the managers `YourPodsApp` wired into
    /// `BackgroundRefreshService`. It's nil when they aren't wired; the app then quits at once.
    static func live(service: BackgroundRefreshService = .shared) -> MacQuitCoordinator? {
        guard let player = service.playerManager, let audio = service.audioManager,
              let podcast = service.podcastManager else { return nil }
        return MacQuitCoordinator(
            save: { LifecycleSaves.saveLocalState(player: player, audio: audio, podcast: podcast) },
            push: { await LifecycleSaves.pushPendingState(player: player, podcast: podcast, quitting: true) },
            flushLocalState: {
                do { _ = try await audio.flushQueuePersistence() }
                catch { logger.error("Quit queue flush failed: \(String(describing: error), privacy: .public)") }
            })
    }
}

/// Calls a reply once, however many times it fires.
@MainActor
private final class ReplyOnce {
    private var reply: (@MainActor @Sendable () -> Void)?
    private let onReply: @MainActor @Sendable (MacQuitReplyReason) -> Void

    init(_ reply: @escaping @MainActor @Sendable () -> Void,
         onReply: @escaping @MainActor @Sendable (MacQuitReplyReason) -> Void) {
        self.reply = reply
        self.onReply = onReply
    }

    func fire(_ reason: MacQuitReplyReason) {
        guard let r = reply else { return }
        reply = nil
        onReply(reason)
        r()
    }
}
