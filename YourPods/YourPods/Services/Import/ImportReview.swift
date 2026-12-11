// YourPods/YourPods/Services/Import/ImportReview.swift
import Foundation

/// One row's state in the review.
enum ImportRowStatus: Sendable, Equatable {
    case checking
    case ready
    case inLibrary
    case failed(ImportProblem)
}

struct ImportRow: Identifiable, Sendable, Equatable {
    let id: UUID
    var candidate: ImportCandidate
    var status: ImportRowStatus
    var isSelected: Bool

    /// Ready and still-checking rows can be ticked; In library and Can't Add rows can't.
    var isSelectable: Bool { status == .ready || status == .checking }
}

/// A folder's rows, or the rows with no folder.
struct ImportSection: Identifiable, Equatable {
    let folder: String?
    let rows: [ImportRow]
    var id: String { folder.map { "folder:" + $0 } ?? "unfiled" }
}

/// The open review: what was found, what's ticked, what's still checking.
struct ImportReview: Sendable, Equatable {
    var origin: ImportOrigin
    var rows: [ImportRow] = []
    var recoveredCount: Int? = nil
    var fileProblem: ImportFileProblem? = nil
    var searchText = ""
    /// Opened by Try Again on Can't Add: it continues the import whose banner is still up, so its Add keeps that banner's
    /// other Can't Add rows. New input merged into it makes it a fresh import again.
    var isRetry = false
    /// The Can't Add rows Try Again reopened as this review's rows. They stay on Can't Add until this review is Added, so
    /// Cancel leaves them where they were; Add takes them off just before it lists this review's own failures.
    var retriedAttentionIDs: Set<UUID> = []

    var totalCount: Int { rows.count }
    var checkedCount: Int { rows.filter { $0.status != .checking }.count }
    var isChecking: Bool { rows.contains { $0.status == .checking } }
    var selectedCount: Int { rows.filter { $0.isSelected && $0.isSelectable }.count }
    var cantAddRows: [ImportRow] {
        rows.filter { if case .failed = $0.status { return true } else { return false } }
    }

    /// One section per folder, in file order, then the rows with no folder. Can't Add rows are not in any section;
    /// the search narrows by title or publisher.
    func sections() -> [ImportSection] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let visible = rows.filter { row in
            if case .failed = row.status { return false }
            guard !query.isEmpty else { return true }
            return row.candidate.displayTitle.lowercased().contains(query)
                || (row.candidate.publisher ?? "").lowercased().contains(query)
        }
        var folders: [String] = []
        var byFolder: [String: [ImportRow]] = [:]
        var unfiled: [ImportRow] = []
        for row in visible {
            guard let folder = row.candidate.folder else { unfiled.append(row); continue }
            if byFolder[folder] == nil { folders.append(folder) }
            byFolder[folder, default: []].append(row)
        }
        var sections = folders.map { ImportSection(folder: $0, rows: byFolder[$0] ?? []) }
        if !unfiled.isEmpty { sections.append(ImportSection(folder: nil, rows: unfiled)) }
        return sections
    }
}

/// A show the user tapped Add on, waiting for its turn.
struct ImportQueueItem: Identifiable, Sendable, Equatable {
    let id: UUID
    let candidate: ImportCandidate
}

/// A show that couldn't be added, listed on Can't Add with its reason.
struct ImportAttentionItem: Identifiable, Sendable, Equatable {
    let id: UUID
    let candidate: ImportCandidate
    let problem: ImportProblem
}

/// The Library banner's numbers.
struct ImportProgress: Sendable, Equatable {
    var added = 0
    var processed = 0
    var total = 0
    var isFinished = false
}

/// What the importer tells VoiceOver: when checking finishes and when the queue finishes, never per feed.
enum ImportAnnouncement: Sendable, Equatable {
    case checkingFinished(ready: Int, cantAdd: Int)
    case queueFinished(added: Int, cantAdd: Int)
}
