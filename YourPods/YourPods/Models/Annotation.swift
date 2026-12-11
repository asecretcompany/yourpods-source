import SwiftData
import Foundation

/// Local annotation (note) attached to a podcast episode.
///
/// Available to ALL users locally. Cloud sync via `POST /annotations/sync`
/// is gated behind YourPods Pro. This matches the Podcast Groups pattern —
/// local feature for everyone, sync for Pro.
@Model
final class Annotation {
    /// Client-generated UUID (matches server `id` field).
    /// Named `annotationId` to avoid colliding with SwiftData's synthesized
    /// `PersistentModel.id` property (which is a `PersistentIdentifier`).
    ///
    /// Must be lowercase: the server parses ids case-insensitively but
    /// always renders them lowercase in responses, and `fetchAnnotation`'s
    /// lookup lowercases too — minting uppercase (Foundation's
    /// `UUID().uuidString` default) made every server round-trip miss the
    /// local row and insert a permanent duplicate.
    @Attribute(.unique) var annotationId: String
    /// RSS `<enclosure url>` — primary key for episode identity across devices.
    var episodeUrl: String
    /// RSS feed URL — identifies the podcast.
    var podcastUrl: String
    /// RSS `<guid>` if available.
    var episodeGuid: String?
    /// Playback position in seconds where the note was created.
    var timestampSec: Double
    /// Note body text (required).
    var noteText: String
    /// Chapter title at the time of note creation.
    var chapterTitle: String?
    /// Chapter start time in seconds.
    var chapterStartSec: Double?
    /// Highlighted transcript text.
    var transcriptText: String?
    /// Transcript segment start time in seconds.
    var transcriptStartSec: Double?
    /// Transcript segment end time in seconds.
    var transcriptEndSec: Double?
    /// Semantic color name: "blue", "green", "purple", "yellow", "red", or nil (default).
    var color: String?
    /// Normalized tag array (lowercase, hyphenated).
    var tags: [String]
    /// Soft-delete flag for tombstone propagation (the wire's `deleted`).
    ///
    /// Never name a stored property after an `NSManagedObject` accessor: stored as
    /// `deleted`, it read `NSManagedObject.isDeleted` — `false` — after every save on
    /// iOS 26, and the note's next save wrote that `false` back, reviving the deleted
    /// note. `originalName` carries the stored value across the rename.
    /// `ModelAttributeNameGuardTests` enforces the rule for every model.
    @Attribute(originalName: "deleted") var isSoftDeleted: Bool
    /// True when local changes haven't been synced to the server yet.
    var isDirty: Bool
    /// When this annotation was created locally.
    var createdAt: Date
    /// Last local modification time.
    var updatedAt: Date
    /// Last successful sync time (nil = never synced).
    var syncedAt: Date?
    /// Which fields this device changed since the note was last pushed (`AnnotationEditedFields`' raw bits). `0` means
    /// "unknown" (dirtied by an older build, or by `markAllDirtyForResync`) and, like a new note's `.all`, is pushed whole.
    /// A partial set is the only one a pulled row can merge into.
    var editedFieldsRaw: Int = 0

    /// `editedFieldsRaw` as an option set.
    var editedFields: AnnotationEditedFields {
        get { AnnotationEditedFields(rawValue: editedFieldsRaw) }
        set { editedFieldsRaw = newValue.rawValue }
    }

    // MARK: - Episode Snapshot (denormalized for offline browsing)

    var podcastTitle: String?
    var episodeTitle: String?
    var artUrl: String?
    var episodeDescription: String?
    var durationSec: Double?
    /// VTT/SRT URL — required in snapshot for web transcript viewer linking.
    var transcriptUrl: String?

    init(
        annotationId: String = UUID().uuidString.lowercased(),
        episodeUrl: String,
        podcastUrl: String,
        episodeGuid: String? = nil,
        timestampSec: Double,
        noteText: String,
        chapterTitle: String? = nil,
        chapterStartSec: Double? = nil,
        transcriptText: String? = nil,
        transcriptStartSec: Double? = nil,
        transcriptEndSec: Double? = nil,
        color: String? = nil,
        tags: [String] = [],
        isSoftDeleted: Bool = false,
        isDirty: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        syncedAt: Date? = nil,
        podcastTitle: String? = nil,
        episodeTitle: String? = nil,
        artUrl: String? = nil,
        episodeDescription: String? = nil,
        durationSec: Double? = nil,
        transcriptUrl: String? = nil
    ) {
        self.annotationId = annotationId
        self.episodeUrl = episodeUrl
        self.podcastUrl = podcastUrl
        self.episodeGuid = episodeGuid
        self.timestampSec = timestampSec
        self.noteText = noteText
        self.chapterTitle = chapterTitle
        self.chapterStartSec = chapterStartSec
        self.transcriptText = transcriptText
        self.transcriptStartSec = transcriptStartSec
        self.transcriptEndSec = transcriptEndSec
        self.color = color
        self.tags = tags
        self.isSoftDeleted = isSoftDeleted
        self.isDirty = isDirty
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.syncedAt = syncedAt
        self.podcastTitle = podcastTitle
        self.episodeTitle = episodeTitle
        self.artUrl = artUrl
        self.episodeDescription = episodeDescription
        self.durationSec = durationSec
        self.transcriptUrl = transcriptUrl
    }
}

/// What a note edit does to the note's clip range (`transcriptStartSec` / `transcriptEndSec`).
enum NoteClipEdit: Equatable, Sendable {
    /// Leave the stored range as it is.
    case unchanged
    /// Remove the range. The quoted `transcriptText` stays.
    case cleared
    /// Replace the range.
    case set(startSec: Double, endSec: Double)
}

/// The fields of a note this device has changed since its last push. A pulled row fills in the rest (field merge before
/// push, `ProSyncOrchestrator.syncAnnotations`).
struct AnnotationEditedFields: OptionSet, Sendable {
    let rawValue: Int
    static let text = Self(rawValue: 1)
    static let color = Self(rawValue: 2)
    static let tags = Self(rawValue: 4)
    static let time = Self(rawValue: 8)
    static let clip = Self(rawValue: 16)
    static let all: Self = [.text, .color, .tags, .time, .clip]

    /// Some fields, not none and not all: the only set a pulled row can merge into.
    var isPartial: Bool { !isEmpty && self != .all }
}
