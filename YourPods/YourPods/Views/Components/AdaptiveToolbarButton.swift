import SwiftUI

/// Displays an existing action. The caller owns its placement, validation and effects.
struct AdaptiveToolbarButton: View {
    enum Semantic { case close, cancel, confirm, action }

    private let title: LocalizedStringResource
    private let systemImage: String
    private let semantic: Semantic
    private let action: @MainActor () -> Void

    init(_ title: LocalizedStringResource, systemImage: String, semantic: Semantic,
         action: @escaping @MainActor () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.semantic = semantic
        self.action = action
    }

    var body: some View {
        #if os(iOS)
        if #available(iOS 26, *) {
            switch semantic {
            case .close:
                Button(role: .close, action: action)
            case .confirm:
                Button(role: .confirm, action: action) {
                    Label(title, systemImage: systemImage)
                }
            case .cancel:
                Button(role: .cancel, action: action) {
                    Label(title, systemImage: systemImage)
                }
            case .action:
                Button(action: action) {
                    Label(title, systemImage: systemImage)
                }
            }
        } else {
            textButton
        }
        #else
        textButton
        #endif
    }

    private var textButton: some View {
        Button(title, role: semantic == .cancel ? .cancel : nil, action: action)
    }
}

extension ToolbarContent {
    /// Keep the main action available before secondary shortcuts enter system overflow.
    @ToolbarContentBuilder
    func prioritizeToolbarAction(_ primary: Bool = true) -> some ToolbarContent {
        #if os(iOS)
        if #available(iOS 27, *) {
            self.visibilityPriority(primary ? .high : .low)
        } else {
            self
        }
        #else
        self
        #endif
    }
}
