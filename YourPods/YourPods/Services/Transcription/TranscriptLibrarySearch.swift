import Foundation

/// Derived immutable in-memory index; canonical records remain the content authority.
struct TranscriptSearchCorpus: Sendable {
    fileprivate struct Reference: Sendable {
        let recordIndex: Int
        let cueIndex: Int
        let textIndex: Int
    }
    fileprivate let records: [TranscriptRecord]
    fileprivate let texts: [String]
    fileprivate let references: [Reference]
    var cueCount: Int { references.count }
    var uniqueTextCount: Int { texts.count }
}

enum TranscriptLibrarySearch {
    /// Prepare once after source selection, on the caller's owned background worker.
    static func prepare(records: [TranscriptRecord]) throws -> TranscriptSearchCorpus {
        try Task.checkCancellation()
        let orderedRecords = records.sorted(by: episodePrecedes)
        try Task.checkCancellation()
        var textIndices: [Data: Int] = [:]
        var texts: [String] = []
        var references: [TranscriptSearchCorpus.Reference] = []
        for (recordIndex, record) in orderedRecords.enumerated() {
            try Task.checkCancellation()
            var cueOrder: [(index: Int, seek: TimeInterval?)] = []
            cueOrder.reserveCapacity(record.cues.count)
            for (cueIndex, cue) in record.cues.enumerated() {
                try Task.checkCancellation()
                let result = TranscriptSearchResult(episode: record.episode, cue: cue,
                    cueIndex: cueIndex, source: record.source, inputSource: record.inputSource)
                cueOrder.append((cueIndex, result.seekPosition))
            }
            try Task.checkCancellation()
            cueOrder.sort { left, right in
                switch (left.seek, right.seek) {
                case (.some(let a), .some(let b)): a == b ? left.index < right.index : a < b
                case (.some, .none): true
                case (.none, .some): false
                case (.none, .none): left.index < right.index
                }
            }
            try Task.checkCancellation()
            for cue in cueOrder {
                try Task.checkCancellation()
                let text = record.cues[cue.index].text
                // String hashing equates canonically equivalent Unicode; preserve exact original bytes.
                let bytes = Data(text.utf8)
                let textIndex: Int
                if let existing = textIndices[bytes] {
                    textIndex = existing
                } else {
                    textIndex = texts.count
                    texts.append(text)
                    textIndices[bytes] = textIndex
                }
                references.append(.init(recordIndex: recordIndex, cueIndex: cue.index, textIndex: textIndex))
            }
        }
        try Task.checkCancellation()
        return TranscriptSearchCorpus(records: orderedRecords, texts: texts, references: references)
    }

    /// Passages the search window lists; past this it says so instead.
    static let displayLimit = 300

    /// Every query evaluates each byte-distinct original text and materializes the matching cues, in order,
    /// up to `limit` of them (all, when nil).
    static func findMatches(query: String, in corpus: TranscriptSearchCorpus, limit: Int? = nil) -> [TranscriptSearchResult] {
        guard query.count >= TranscriptSearchHelper.minimumQueryLength else { return [] }
        var matched = [Bool](repeating: false, count: corpus.texts.count)
        for (index, text) in corpus.texts.enumerated() {
            guard !Task.isCancelled else { return [] }
            matched[index] = text.localizedCaseInsensitiveContains(query)
        }
        var results: [TranscriptSearchResult] = []
        for reference in corpus.references {
            guard !Task.isCancelled else { return [] }
            // A two-letter query matches most cues of a large library; stop building results at the limit.
            if let limit, results.count >= limit { break }
            guard matched[reference.textIndex] else { continue }
            let record = corpus.records[reference.recordIndex]
            results.append(TranscriptSearchResult(episode: record.episode,
                cue: record.cues[reference.cueIndex], cueIndex: reference.cueIndex,
                source: record.source, inputSource: record.inputSource))
        }
        guard !Task.isCancelled else { return [] }
        return results
    }

    /// Pure matching over copied values. Library callers execute this work off main.
    static func findMatches(query: String, in records: [TranscriptRecord]) -> [TranscriptSearchResult] {
        guard query.count >= TranscriptSearchHelper.minimumQueryLength else { return [] }
        var results: [TranscriptSearchResult] = []
        // Episode ordering is constant across its cues; sort it once rather than sorting every hit.
        for record in records.sorted(by: episodePrecedes) {
            if Task.isCancelled { return [] }
            var hits: [TranscriptSearchResult] = []
            for (index, cue) in record.cues.enumerated() {
                if Task.isCancelled { return [] }
                guard cue.text.localizedCaseInsensitiveContains(query) else { continue }
                hits.append(TranscriptSearchResult(episode: record.episode, cue: cue,
                    cueIndex: index, source: record.source, inputSource: record.inputSource))
            }
            hits.sort { left, right in
                switch (left.seekPosition, right.seekPosition) {
                case (.some(let a), .some(let b)): a == b ? left.cueIndex < right.cueIndex : a < b
                case (.some, .none): true
                case (.none, .some): false
                case (.none, .none): left.cueIndex < right.cueIndex
                }
            }
            results.append(contentsOf: hits)
        }
        return results
    }

    private static func episodePrecedes(_ left: TranscriptRecord, _ right: TranscriptRecord) -> Bool {
        let a = left.episode
        let b = right.episode
        let leftDate = a.publishedAt ?? .distantPast
        let rightDate = b.publishedAt ?? .distantPast
        if leftDate != rightDate { return leftDate > rightDate }
        let titles = a.podcastTitle.localizedStandardCompare(b.podcastTitle)
        if titles != .orderedSame { return titles == .orderedAscending }
        if a.id.entityIdentifier != b.id.entityIdentifier { return a.id.entityIdentifier < b.id.entityIdentifier }
        return left.source.rawValue < right.source.rawValue
    }
}
