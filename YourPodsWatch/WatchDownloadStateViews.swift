import SwiftUI

/// What the Watch says about an episode's download while it waits on the iPhone, can't happen without it, or failed.
/// One copy for every screen, so the player, the episode list and the queue name each state
/// the same way. These live under `YourPodsWatch/` on purpose: the Watch catalog is the one that resolves them.
enum WatchDownloadCopy {
    static var fromPhone: String {
        String(localized: "watch.download.fromPhone", defaultValue: "From iPhone",
               comment: "Apple Watch download control while the iPhone sends this episode's file. Very short: watch screen.")
    }

    static var needsPhone: String {
        String(localized: "watch.download.needsPhone", defaultValue: "Needs your iPhone",
               comment: "The Watch can't download this episode itself: the feed needs a login the Watch doesn't have. Very short.")
    }

    static var failed: String {
        String(localized: "watch.download.failed", defaultValue: "Couldn't download",
               comment: "A download to the Watch failed. Tapping retries. Very short.")
    }
}

/// The full-width download control for the states that wait on the iPhone or failed, shared by the two player screens.
/// The other states keep the screens' own controls, so this draws nothing for them. Every one has an exit:
/// "From iPhone" has a Cancel, and "Needs your iPhone" and "Couldn't download" are retries, which ask the iPhone first.
struct WatchDownloadStateControl: View {
    let state: WatchDownloadHygiene.RowState
    /// Run when the listener taps a retry: ask for the episode again.
    let retry: () -> Void
    /// Run when the listener cancels while the iPhone sends the file: stop waiting, and tell the iPhone to stop.
    let cancel: () -> Void

    var body: some View {
        switch state {
        case .fromPhone:
            VStack(spacing: 4) {
                // The Watch gets no byte progress from the iPhone's transfer, so the indicator doesn't fill.
                HStack(spacing: 6) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text(WatchDownloadCopy.fromPhone)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                Button(action: cancel) {
                    Label("Cancel", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        case .needsPhone:
            retryButton(WatchDownloadCopy.needsPhone, systemImage: "iphone", tint: nil)
        case .failed:
            retryButton(WatchDownloadCopy.failed, systemImage: "exclamationmark.arrow.circlepath", tint: .red)
        case .downloaded, .downloading, .notDownloaded:
            EmptyView()
        }
    }

    /// A state that a tap retries, read by VoiceOver as its own text with the retry hint.
    private func retryButton(_ title: String, systemImage: String, tint: Color?) -> some View {
        Button(action: retry) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(tint)
        .accessibilityHint(String(localized: "a11y.watch.download.retry.hint", defaultValue: "Tries the download again.",
                                  comment: "VoiceOver hint on the failed-download button. Heard, not read."))
    }
}

/// The status glyph of an episode row for the same three states, shared by the Library episode list and the queue.
/// Each glyph is named by its state's text, which VoiceOver reads when the row doesn't carry its own label. The other
/// states keep the rows' own glyphs.
struct WatchDownloadStateGlyph: View {
    let state: WatchDownloadHygiene.RowState

    var body: some View {
        switch state {
        case .fromPhone:
            Label {
                Text(WatchDownloadCopy.fromPhone)
            } icon: {
                ProgressView()
                    .frame(width: 20, height: 20)
                    .accessibilityHidden(true)
            }
            .labelStyle(.iconOnly)
        case .needsPhone:
            Label(WatchDownloadCopy.needsPhone, systemImage: "iphone")
                .labelStyle(.iconOnly)
                .foregroundColor(.gray)
        case .failed:
            Label(WatchDownloadCopy.failed, systemImage: "exclamationmark.arrow.circlepath")
                .labelStyle(.iconOnly)
                .foregroundColor(.red)
        case .downloaded, .downloading, .notDownloaded:
            EmptyView()
        }
    }
}
