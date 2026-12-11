// YourPods/YourPods/Services/WatchLibrarySyncRow.swift
// Compiled into the Watch app, and into the iOS and Mac apps through their YourPods/YourPods sources (YourPodsTests
// covers it there). Foundation only.
import Foundation

/// Where the watch's latest library request to the iPhone stands.
enum WatchLibraryLoadState {
    /// No request is in flight and the last one, if any, was answered.
    case idle
    /// A request was sent and the reply has not arrived.
    case loading
    /// The last request could not be sent, was not answered, or the phone could not read its library.
    case failed
}

/// The Sync with iPhone row at the top of the Apple Watch Library. It replaced the Library's toolbar refresh control,
/// which sent SwiftUI into a layout loop on watchOS 27 (0x8BADF00D, 2026-11-22).
enum WatchLibrarySyncRow: Equatable {
    /// The iPhone is in reach and nothing is in flight: a tap asks it for the library.
    case syncNow
    /// A request is in flight. It ends in a reply or a failure on its own, even if the iPhone leaves reach meanwhile.
    case syncing
    /// The last request failed and the iPhone is in reach: a tap asks again.
    case failed
    /// The iPhone is out of reach: asking would fail at once. The row turns back into Sync with iPhone when it returns.
    case phoneNotReachable

    init(loadState: WatchLibraryLoadState, isPhoneReachable: Bool) {
        switch loadState {
        case .loading: self = .syncing
        case _ where !isPhoneReachable: self = .phoneNotReachable
        case .failed: self = .failed
        case .idle: self = .syncNow
        }
    }

    /// Whether a tap asks the iPhone again.
    var isTappable: Bool { self == .syncNow || self == .failed }
}
