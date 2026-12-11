import Foundation
import CryptoKit

/// What this device last successfully uploaded to a Nextcloud notes backend.
///
/// Notes sync had no memory: every cycle re-uploaded every episode's note file,
/// one sequential request each, whether or not anything had changed. The feature
/// is opt-in and off by default, which is the only reason that has stayed quiet —
/// for a user who enables it with a few hundred notes it adds a few hundred serial
/// round-trips to every sync.
///
/// **Content-addressed, not time-based.** A digest of what was uploaded answers the
/// only question that matters — "is the remote copy already this?" — without
/// trusting either clock. A note edited on another device and pulled back down
/// still uploads; a clock that jumps cannot suppress a real change; and a failed
/// upload records nothing, so it retries next cycle for free.
///
/// Keyed per profile: two servers are two separate destinations, and what this
/// device sent to one says nothing about the other.
struct NotesUploadLedger {

    static func defaultsKey(profileId: String) -> String {
        "nextcloudNotesUploadLedger_\(profileId)"
    }

    private let key: String
    private let defaults: UserDefaults
    private var digests: [String: String]
    /// Set by `record`, cleared by `flush`. The write is coalesced because `record` is
    /// called once per successful upload, and writing the whole blob each time would be
    /// quadratic in the number of notes.
    private var dirty = false

    init(profileId: String, defaults: UserDefaults = .standard) {
        self.key = Self.defaultsKey(profileId: profileId)
        self.defaults = defaults
        self.digests = defaults.dictionary(forKey: Self.defaultsKey(profileId: profileId)) as? [String: String] ?? [:]
    }

    /// Stable across launches — unlike `String.hashValue`, which is seeded per process
    /// and would make every cold launch look like a library-wide edit.
    static func digest(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func needsUpload(id: String, content: String) -> Bool {
        digests[id] != Self.digest(content)
    }

    /// Called only after the server has accepted the upload. Recording on attempt
    /// rather than on success would silently drop the note that failed.
    mutating func record(id: String, content: String) {
        digests[id] = Self.digest(content)
        dirty = true
    }

    /// Forget entries for notes that no longer exist. Without it the ledger grows
    /// without bound, and a reused id would be suppressed on the strength of a
    /// record about entirely different content.
    /// Also the flush point: both notes services call this once, at the end of every
    /// sync path, so the coalesced `record` writes land exactly once per cycle.
    mutating func prune(keeping ids: Set<String>) {
        let kept = digests.filter { ids.contains($0.key) }
        if kept.count != digests.count {
            digests = kept
            dirty = true
        }
        flush()
    }

    /// Write the coalesced changes. An upload recorded but not yet flushed costs one
    /// redundant re-upload next cycle — the safe direction.
    mutating func flush() {
        guard dirty else { return }
        dirty = false
        persist()
    }

    private func persist() {
        defaults.set(digests, forKey: key)
    }
}
