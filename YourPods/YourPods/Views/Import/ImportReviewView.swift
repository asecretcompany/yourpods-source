// YourPods/YourPods/Views/Import/ImportReviewView.swift
import SwiftUI

/// The review: what was found, ticked by default, with Can't Add apart. Nothing is added until Add.
struct ImportReviewView: View {
    let importer: PodcastImporter
    let onAdded: () -> Void
    let onCancel: () -> Void
    var onTryAnotherFile: (() -> Void)?

    @State private var showCantAdd = false

    init(importer: PodcastImporter, onAdded: @escaping () -> Void, onCancel: @escaping () -> Void,
         onTryAnotherFile: (() -> Void)? = nil) {
        self.importer = importer
        self.onAdded = onAdded
        self.onCancel = onCancel
        self.onTryAnotherFile = onTryAnotherFile
    }

    /// One show needs no Select All.
    static func showsSelectionControls(rowCount: Int) -> Bool { rowCount >= 2 }
    /// A search field only for a long list.
    static func showsSearch(rowCount: Int) -> Bool { rowCount > 10 }

    /// The bottom bar's main button: its words, and whether it can be tapped.
    struct PrimaryButton: Equatable {
        let label: String
        let isEnabled: Bool
    }

    /// With shows ticked it is Add, which may be tapped while rows are still checking. With none ticked and
    /// some rows that couldn't be added it is Continue, which goes on to Can't Add and its actions, offline
    /// at the start too; it waits for the checks, because a row still checking may yet be addable.
    static func primaryButton(selectedCount: Int, isChecking: Bool, cantAddCount: Int) -> PrimaryButton {
        if selectedCount > 0 {
            return PrimaryButton(label: ImportStrings.addButton(count: selectedCount), isEnabled: true)
        }
        if cantAddCount > 0 {
            return PrimaryButton(label: ImportStrings.continueToCantAdd, isEnabled: !isChecking)
        }
        return PrimaryButton(label: ImportStrings.addButton(count: 0), isEnabled: false)
    }

    var body: some View {
        if let review = importer.review {
            if let problem = review.fileProblem {
                problemView(problem, origin: review.origin)
            } else {
                list(review)
                    .safeAreaInset(edge: .bottom) { bottomBar(review) }
            }
        }
    }

    // MARK: - The list

    private func list(_ review: ImportReview) -> some View {
        let sections = review.sections()
        let hasFolders = sections.contains { $0.folder != nil }
        return List {
            Section {
                header(review)
                if Self.showsSelectionControls(rowCount: review.totalCount) {
                    HStack {
                        Button(ImportStrings.selectAll) { importer.selectAll() }
                        Spacer()
                        Button(ImportStrings.selectNone) { importer.selectNone() }
                    }
                    .buttonStyle(.borderless)
                }
                if Self.showsSearch(rowCount: review.totalCount) {
                    TextField(ImportStrings.searchPlaceholder, text: Binding(
                        get: { importer.review?.searchText ?? "" },
                        set: { importer.setSearchText($0) }))
                        .autocorrectionDisabled()
                }
            }
            ForEach(sections) { section in
                Section {
                    ForEach(section.rows) { row in
                        ImportRowView(row: row) { importer.toggle(row.id) }
                    }
                } header: {
                    if let folder = section.folder {
                        folderHeader(folder, rows: section.rows)
                    } else if hasFolders {
                        Text(ImportStrings.otherPodcasts)
                    }
                }
            }
            if !review.cantAddRows.isEmpty {
                Section {
                    DisclosureGroup(ImportStrings.cantAddHeader(count: review.cantAddRows.count), isExpanded: $showCantAdd) {
                        ForEach(review.cantAddRows) { row in
                            CantAddRowView(row: row)
                        }
                    }
                }
            }
        }
    }

    private func header(_ review: ImportReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ImportStrings.reviewHeader(count: review.totalCount, origin: review.origin))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if review.isChecking {
                ProgressView(value: Double(review.checkedCount), total: Double(max(review.totalCount, 1)))
                    .accessibilityHidden(true)    // the line below says the same, in words
                Text(ImportStrings.checking(checked: review.checkedCount, total: review.totalCount))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let recovered = review.recoveredCount {
                Label(ImportStrings.recovered(count: recovered), systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }

    private func folderHeader(_ folder: String, rows: [ImportRow]) -> some View {
        let selectable = rows.filter(\.isSelectable)
        let selected = selectable.filter(\.isSelected).count
        let allSelected = !selectable.isEmpty && selected == selectable.count
        return HStack {
            Text(ImportStrings.folderHeader(name: folder, count: rows.count))
            Spacer()
            Button(allSelected ? ImportStrings.selectNone : ImportStrings.selectAll) {
                importer.setFolder(folder, selected: !allSelected)
            }
            .buttonStyle(.borderless)
            .font(.footnote)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ImportAccessibility.folderHeaderLabel(name: folder, count: rows.count, selected: selected))
        .accessibilityAddTraits(.isHeader)
        .accessibilityAction(named: ImportAccessibility.folderAction(allSelected: allSelected)) {
            importer.setFolder(folder, selected: !allSelected)
        }
    }

    private func bottomBar(_ review: ImportReview) -> some View {
        let primary = Self.primaryButton(selectedCount: review.selectedCount, isChecking: review.isChecking,
                                         cantAddCount: review.cantAddRows.count)
        return HStack {
            Button(ImportStrings.cancel, role: .cancel) { onCancel() }
            Spacer()
            // Add and Continue are the same step: `add()` queues what is ticked and moves Can't Add rows to the banner's list.
            Button(primary.label) {
                importer.add()
                onAdded()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!primary.isEnabled)
        }
        .padding()
        .background(.bar)
    }

    // MARK: - A file that gave nothing

    private func problemView(_ problem: ImportFileProblem, origin: ImportOrigin) -> some View {
        ContentUnavailableView {
            Label(ImportStrings.fileProblem(problem, origin: origin), systemImage: "doc.questionmark")
        } actions: {
            if case .file = origin, let onTryAnotherFile {
                Button(ImportStrings.tryAnotherFile) { onTryAnotherFile() }
                    .buttonStyle(.borderedProminent)
            }
            Button(ImportStrings.cancel) { onCancel() }
        }
    }
}

/// One show: tick, artwork, name, publisher and state. One VoiceOver element with a toggle trait.
private struct ImportRowView: View {
    let row: ImportRow
    let toggle: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // At accessibility sizes the text goes under the artwork instead of being squeezed beside it.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        Button(action: toggle) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: row.isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(row.isSelectable ? Color.accentColor : Color.secondary)
                layout {
                    CachedAsyncImage(url: URL(string: row.candidate.artworkURL ?? "")) { image in
                        image.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                            .overlay { Image(systemName: "waveform").foregroundStyle(.secondary) }
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ImportStrings.title(for: row.candidate))
                            .font(.body)
                            .foregroundStyle(.primary)
                        if let publisher = row.candidate.publisher, !publisher.isEmpty {
                            Text(publisher).font(.subheadline).foregroundStyle(.secondary)
                        }
                        switch row.status {
                        case .checking: Text(ImportStrings.statusChecking).font(.caption).foregroundStyle(.secondary)
                        case .inLibrary: Text(ImportStrings.statusInLibrary).font(.caption).foregroundStyle(.secondary)
                        case .ready, .failed: EmptyView()
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!row.isSelectable)
        .opacity(row.status == .inLibrary ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ImportAccessibility.rowLabel(title: ImportStrings.title(for: row.candidate),
                                                         publisher: row.candidate.publisher, folder: row.candidate.folder))
        .accessibilityValue(ImportAccessibility.rowValue(row))
        .accessibilityAddTraits(.isToggle)
    }
}

/// A row under Can't Add: its name and the reason, read as one.
private struct CantAddRowView: View {
    let row: ImportRow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ImportStrings.title(for: row.candidate))
            if case .failed(let problem) = row.status {
                Text(ImportStrings.reason(problem)).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
