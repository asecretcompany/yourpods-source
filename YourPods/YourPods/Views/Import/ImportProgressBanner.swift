// YourPods/YourPods/Views/Import/ImportProgressBanner.swift
import SwiftUI

/// The Library banner. While adding: "Adding podcasts · 84 of 137", a bar and Stop. When done: the
/// summary, which opens Can't Add when something couldn't be added, and Dismiss.
struct ImportProgressBanner: View {
    /// What Can't Add asked for while its sheet was still on screen, waiting for the sheet to go (M5). `.search(nil)` is a
    /// request with no name, which opens an empty Search; having no request at all is `nil`. `.retry` is Try Again, which opens
    /// a review the root presents as a sheet.
    enum PendingAction: Equatable { case search(String?), retry }

    let importer: PodcastImporter
    let onSearch: (String?) -> Void
    let addWithPassword: (_ url: String, _ username: String, _ password: String) async throws -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pendingAction: PendingAction?

    /// What the Can't Add sheet's `onDismiss` does (M5): runs the search or the retry the sheet reported, if any, and leaves none
    /// pending. With the Search tab hidden, `searchForPodcast` presents Search as a root sheet, and a retry opens a review that the
    /// root presents as one. A sheet can't present while another is still dismissing, so acting while Can't Add is on screen would
    /// lose the request.
    static func runPendingAction(_ pending: PendingAction?, onSearch: (String?) -> Void, onRetry: () -> Void) -> PendingAction? {
        switch pending {
        case .search(let name)?: onSearch(name)
        case .retry?: onRetry()
        case nil: break
        }
        return nil
    }

    var body: some View {
        @Bindable var importer = importer
        if let progress = importer.progress {
            // At accessibility sizes the message and its button stack, so neither is squeezed.
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if progress.isFinished {
                    finished(progress)
                } else {
                    adding(progress)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.thinMaterial)
            .sheet(isPresented: $importer.isShowingAttention, onDismiss: {
                pendingAction = Self.runPendingAction(pendingAction, onSearch: onSearch, onRetry: { importer.retryUnreachable() })
            }) {
                ImportAttentionView(importer: importer, onSearch: { pendingAction = .search($0) },
                                    onRetry: { pendingAction = .retry }, addWithPassword: addWithPassword)
            }
        }
    }

    @ViewBuilder
    private func adding(_ progress: ImportProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ImportStrings.adding(added: progress.added, total: progress.total))
                .font(.subheadline)
            ProgressView(value: Double(progress.processed), total: Double(max(progress.total, 1)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ImportAccessibility.bannerAdding(added: progress.added, total: progress.total))
        Button(ImportStrings.stop) { importer.stop() }
            .buttonStyle(.bordered)
    }

    @ViewBuilder
    private func finished(_ progress: ImportProgress) -> some View {
        let problems = importer.attention.count
        let summary = Label(ImportStrings.finished(added: progress.added, cantAdd: problems),
                            systemImage: problems > 0 ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(.primary)
        // Only a button when there is something to open: a disabled one would read "dimmed" to VoiceOver.
        Group {
            if problems > 0 {
                Button { importer.isShowingAttention = true } label: { summary }
                    .buttonStyle(.plain)
            } else {
                summary
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Button(ImportStrings.dismiss) { importer.dismissProgress() }
            .buttonStyle(.borderless)
    }
}
