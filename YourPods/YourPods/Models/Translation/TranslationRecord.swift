import Foundation

/// The two record kinds the translations route carries.
enum TranslationKind: String, Codable, Sendable, CaseIterable {
    case translation
    case transcript
}

/// Who produced a record. An OBJECT on the wire, never a string.
struct TranslationEngine: Codable, Sendable, Equatable {
    var transcribe: String? = nil
    var translate: String? = nil

    /// The token this app writes for text translated on the device by Apple's session.
    static let appleTranslation = "apple-translation"
    /// The server drops a token outside this pattern as `bad_engine`.
    static let tokenPattern = #"^[a-z0-9][a-z0-9.-]{0,63}$"#
}

/// One translation or transcript record, in the field names of the sync contract. Nil fields are omitted on
/// the wire, never sent as `null`.
struct TranslationRecord: Codable, Sendable, Equatable {
    var feedUrl: String
    var guid: String? = nil
    var enclosureUrl: String? = nil
    var kind: TranslationKind
    var lang: String
    var sourceLang: String? = nil
    var engine: TranslationEngine? = nil
    /// Transcript records only.
    var origin: String? = nil
    /// The client's edit time, an RFC 3339 UTC stamp with milliseconds.
    var updatedAt: String? = nil
    var source: TranslationSourceHashes? = nil
    var text: TranslationText? = nil
    var durationSec: Int? = nil
    var cueCount: Int? = nil
    var cues: [TranslationCue]? = nil
    var deleted: Bool? = nil
    /// Replies only. The server's cursor for this row; never pushed.
    var serverUpdatedAt: String? = nil

    /// A copy safe to push: the server's cursor is not part of a request.
    var forPush: TranslationRecord {
        var copy = self
        copy.serverUpdatedAt = nil
        return copy
    }

    /// The tombstone for `record`: its identity, kind and language, the deletion time, and `deleted: true`.
    static func tombstone(of record: TranslationRecord, updatedAt: String) -> TranslationRecord {
        TranslationRecord(feedUrl: record.feedUrl, guid: record.guid, enclosureUrl: record.enclosureUrl,
                          kind: record.kind, lang: record.lang, updatedAt: updatedAt, deleted: true)
    }
}

struct TranslationText: Codable, Sendable, Equatable {
    var title: String? = nil
    var descriptionHtml: String? = nil
    var chapters: [TranslatedChapter]? = nil
    var ultra: TranslatedUltraText? = nil
}

struct TranslatedChapter: Codable, Sendable, Equatable {
    var startSec: Double
    var title: String
}

struct TranslatedUltraText: Codable, Sendable, Equatable {
    var summary: String? = nil
    var keyPoints: [String]? = nil
    var moments: [TranslatedUltraItem]? = nil
    var topics: [TranslatedUltraItem]? = nil
}

/// A translated Ultra moment or topic. The id is carried verbatim.
struct TranslatedUltraItem: Codable, Sendable, Equatable {
    var id: String
    var title: String
    var summary: String? = nil
}

struct TranslationCue: Codable, Sendable, Equatable {
    var start: Double
    var duration: Double
    var text: String
}

/// Hashes of the source text a translation was made from, so a later edit of the source shows as stale.
struct TranslationSourceHashes: Codable, Sendable, Equatable {
    var title: String? = nil
    var description: String? = nil
    var chapters: String? = nil
    var ultraGeneration: Int? = nil
}

/// A page of records from the server. Lenient: an item that does not decode is skipped and counted, so one
/// row from a newer server or another client never fails the whole page.
struct TranslationItemList: Decodable, Sendable, Equatable {
    let items: [TranslationRecord]
    let skipped: Int

    init(items: [TranslationRecord], skipped: Int = 0) {
        self.items = items
        self.skipped = skipped
    }

    private enum CodingKeys: String, CodingKey {
        case items
    }

    /// Decodes one element without letting its failure reach the array: the wrapper always succeeds.
    private struct Lenient: Decodable {
        let record: TranslationRecord?

        init(from decoder: Decoder) throws {
            record = try? TranslationRecord(from: decoder)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let all = try container.decodeIfPresent([Lenient].self, forKey: .items) ?? []
        let decoded = all.compactMap(\.record)
        self.init(items: decoded, skipped: all.count - decoded.count)
    }
}
