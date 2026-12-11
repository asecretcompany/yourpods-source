import SwiftUI
import AVKit

#if os(iOS)
/// A SwiftUI wrapper around `AVRoutePickerView` — the system AirPlay / Bluetooth
/// output picker. Tapping it presents the system route sheet; the icon highlights
/// (`activeTintColor`) when an external route is active. This is the only
/// "playing on external" indicator — no separate text label.
///
/// Placed beside the transport controls; sized to match the adjacent glyphs and
/// positioned to leave room for a future sibling output button (e.g. Cast).
/// The defaults are the Now Playing bar's colours.
struct RoutePickerView: UIViewRepresentable {
    var tint: UIColor = .label
    var activeTint: UIColor = .tintColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = tint
        view.activeTintColor = activeTint
        view.prioritizesVideoDevices = false
        // AVRoutePickerView ships a built-in VoiceOver label; set explicitly to
        // satisfy the accessibility release gate and keep copy consistent.
        view.accessibilityLabel = RoutePickerView.voiceOverLabel
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
        uiView.activeTintColor = activeTint
    }
}
#else
/// The AirPlay and output picker on the Mac. `player` stays nil:
/// whether that routes our audio is a check on a real Mac.
struct RoutePickerView: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.isRoutePickerButtonBordered = false
        view.setAccessibilityLabel(RoutePickerView.voiceOverLabel)
        return view
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}
#endif

extension RoutePickerView {
    /// One localized key serves both platforms.
    static var voiceOverLabel: String {
        String(localized: "a11y.nowPlaying.audioOutput", defaultValue: "Audio output",
               comment: "VoiceOver label for the AirPlay and Bluetooth output picker in the Now Playing bar.")
    }
}
