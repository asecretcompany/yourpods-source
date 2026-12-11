import AppKit
import SwiftUI

/// Uses the status item's renderer with snapshots only: no status item or animation clock.
public struct BarPreview: View {
    public let state: BarState
    public init(state: BarState) { self.state = state }
    public var body: some View {
        HStack { PreviewRenderer(state: state).accessibilityHidden(true) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(KitLocalization.text("YourPods — menu bar preview"))
            .accessibilityHint(KitLocalization.text("Preview of the current episode and bar layout"))
            .accessibilityValue(state.status.accessibilityDescription + (state.title.isEmpty ? "" : ": " + state.title))
    }
}

private struct PreviewRenderer: NSViewRepresentable {
    let state: BarState
    func makeNSView(context: Context) -> BarContentView {
        let view = BarContentView(animationEnabled: false)
        view.state = state
        return view
    }
    func updateNSView(_ view: BarContentView, context: Context) { view.state = state }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BarContentView, context: Context) -> CGSize? {
        CGSize(width: nsView.intrinsicContentSize.width, height: BarContentView.menuBarHeight)
    }
    static func dismantleNSView(_ view: BarContentView, coordinator: ()) { view.invalidate() }
}
