import SwiftUI

/// The Translate bar under an episode's title: the Translate button, the progress of a running job, why one did not finish, and for a
/// translated episode the label, Show original, Translate again and Remove. It reads the model's flags and builds no text of its own
/// (the page draws the translation), so it is safe on a page that re-renders with every playback tick.
struct TranslationBar: View {
    @Bindable var model: EpisodeTranslationModel

    /// Whether the bar has anything to show. The page leaves it out of its stack otherwise, so an episode that cannot be translated
    /// gains no empty gap under its title.
    static func hasContent(_ model: EpisodeTranslationModel) -> Bool {
        model.phase != .idle || model.translated != nil || model.offersTranslate
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch model.phase {
            case .checking, .translating:
                progress(TranslationCopy.translating)
            case .downloading:
                progress(TranslationCopy.downloading(TranslationCopy.languageName(model.target)))
            case .unavailable:
                Text(TranslationCopy.unavailable)
                    .foregroundStyle(.secondary)
            case .failed:
                Text(TranslationCopy.failed)
                    .foregroundStyle(.secondary)
                Button(TranslationCopy.translateAgain) { Task { await model.translateTapped() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            case .idle:
                if model.translated != nil {
                    translatedRow
                } else if model.offersTranslate {
                    translateButton
                }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Pieces

    /// A small spinner and one line, read as one element (the spinner says nothing the line does not).
    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var translateButton: some View {
        Button {
            Task { await model.translateTapped() }
        } label: {
            Label(TranslationCopy.translate, systemImage: "translate")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityHint(TranslationCopy.translateHint(TranslationCopy.languageName(model.target)))
    }

    /// What a translated episode shows: the label, the toggle between the translation and the original, and the options menu. The
    /// "may be out of date" caption and, at the account's translation limit, how to make room come under them.
    private var translatedRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Label(TranslationCopy.label, systemImage: "translate")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(model.showOriginal ? TranslationCopy.showTranslation : TranslationCopy.showOriginal) {
                    model.showOriginal.toggle()
                }
                .buttonStyle(.borderless)
                .fixedSize()
                optionsMenu
            }
            if model.isOutOfDate {
                Text(TranslationCopy.outOfDate)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if model.syncLimitReached {
                Text(TranslationCopy.syncLimit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var optionsMenu: some View {
        Menu {
            Button(TranslationCopy.translateAgain) { Task { await model.translateTapped() } }
            Button(TranslationCopy.remove, role: .destructive) { Task { await model.remove() } }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .pullDownOnMac()
        .accessibilityLabel(TranslationCopy.options)
        .macTooltip(TranslationCopy.options)
    }
}
