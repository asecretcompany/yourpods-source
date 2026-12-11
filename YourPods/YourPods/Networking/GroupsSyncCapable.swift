// ─── GroupsSyncCapable ────────────────────────────────────────────────────
// Thin protocol enabling push-then-pull group sync without coupling
// PodcastManager to the concrete YourPodsProClient actor.
//
// Implemented by:
//   - YourPodsProClient (production)
//   - SpyGroupsProClient (tests)
// ─────────────────────────────────────────────────────────────────────────

/// Capability interface for the groups sync network calls: the groups list (`syncGroups`, `getGroups`) and which
/// group each show is in (`syncGroupAssignments`, `getGroupAssignments`).
///
/// Conforming types must implement push and pull for both so `PodcastManager.syncGroupsPushThenPull` can enforce
/// push-before-pull ordering without depending on the concrete `YourPodsProClient` actor.
///
/// **Protocol-witness trap:** no requirement below may carry a default
/// parameter value. This codebase has shipped the failure twice
/// (`getCurrentPlayback`) where a defaulted parameter on the
/// concrete method stopped it from witnessing the protocol requirement and the
/// call silently fell through to a no-op default conformance — it compiled,
/// the suite stayed green, and no request was ever sent. `syncGroups` must be
/// declared here and on `YourPodsProClient` with **identical** signatures.
protocol GroupsSyncCapable: Sendable {
    /// Push the full local groups list to the server (replaces server state).
    ///
    /// - Parameters:
    ///   - baseVersion: The last `groupsVersion` this device observed from the
    ///     server (via a prior push or pull), or `nil` for a legacy/versionless
    ///     push. A concurrency check only — it must never be treated as a
    ///     statement about *intent*.
    ///   - allowEmpty: `true` only when the caller is honouring a durably
    ///     recorded, deliberate user action that emptied the local group list
    ///     (see `ManageGroupsView.deleteGroups`). `PodcastManager.syncGroupsPushThenPull`'s
    ///     routine push must never set this to `true` on its own — that is how a
    ///     corrupt or empty local read becomes an account-wide groups wipe.
    /// - Returns: `.success`, or one of the two structured 409 outcomes (see
    ///   `GroupsSyncOutcome`). Only a genuine transport/auth/server failure throws.
    func syncGroups(
        profileName: String,
        groups: [ProGroup],
        baseVersion: Int64?,
        allowEmpty: Bool
    ) async throws -> GroupsSyncOutcome

    /// Pull the current groups list from the server for the given profile.
    func getGroups(profileName: String) async throws -> ProGroupsResponse?

    /// Pull which group each show is in (`GET /groups/assignments`), with the `assignmentsVersion` to echo on the push.
    func getGroupAssignments(profileName: String) async throws -> ProGroupAssignmentsResponse?

    /// Push the full set of show-to-group assignments (`POST /groups/assignments/sync`, a full replace).
    ///
    /// The sync contract ("Assignments — the second writer"): a client pulls and merges first and pushes with the
    /// pulled `baseVersion`, never versionless. `baseVersion` is therefore not optional here.
    ///
    /// - Parameters:
    ///   - assignments: One row per feed URL, naming only groups this device holds.
    ///   - baseVersion: The `assignmentsVersion` of the pull this push was merged from.
    ///   - allowEmpty: `true` only when a person just ungrouped the last grouped show. Never a routine push.
    /// - Returns: `.success`, or one of the structured outcomes (see `GroupAssignmentsSyncOutcome`). Only a genuine
    ///   transport/auth/server failure throws.
    func syncGroupAssignments(
        profileName: String,
        assignments: [ProGroupAssignment],
        baseVersion: Int64,
        allowEmpty: Bool
    ) async throws -> GroupAssignmentsSyncOutcome
}

/// Outcome of a `POST /groups/sync` push.
///
/// The two structured 409s (`version_conflict`, `empty_replace_refused`) are
/// **not** thrown as errors — they are expected control flow that
/// `syncGroupsPushThenPull` handles explicitly. Only a genuine network/auth/
/// server failure throws from `syncGroups`.
enum GroupsSyncOutcome: Equatable {
    /// 2xx. `groupsVersion` is nil on a server that predates the version token.
    case success(groupsVersion: Int64?)
    /// 409 `{"code":"version_conflict","groupsVersion":N,"groups":[...]}` — the
    /// client's `baseVersion` was stale. A non-empty `serverGroups` is the server's
    /// CURRENT state as of this response, a complete read to re-merge from directly.
    /// An empty list, or `nil` for a body whose `groups` is null or absent, is not a
    /// read: an older server answers a failed read-back with an empty list, so
    /// `syncGroupsPushThenPull` confirms it with one `GET /groups` instead.
    case versionConflict(groupsVersion: Int64, serverGroups: [ProGroup]?)
    /// 409 `{"code":"empty_replace_refused","groupsVersion":N,"count":N}` — the
    /// push tried to delete `count` server-side groups without `allowEmpty: true`.
    case emptyReplaceRefused(groupsVersion: Int64, count: Int)
}

/// Outcome of a `POST /groups/assignments/sync` push. As with `GroupsSyncOutcome`, the two structured 409s are control
/// flow, not errors.
enum GroupAssignmentsSyncOutcome: Equatable {
    /// 2xx. `assignmentsVersion` is nil on a body this build cannot read.
    case success(assignmentsVersion: Int64?)
    /// 409 `{"code":"version_conflict","assignmentsVersion":N,"assignments":[...]}`: another writer got in between the
    /// pull and the push. `serverAssignments` is the server's current set, to re-merge from without a second GET.
    case versionConflict(assignmentsVersion: Int64, serverAssignments: [ProGroupAssignment])
    /// 409 `{"code":"empty_replace_refused","assignmentsVersion":N,"count":N}`: the push would have deleted `count`
    /// rows and inserted none, and `allowEmpty` was not set.
    case emptyReplaceRefused(assignmentsVersion: Int64, count: Int)
    /// The encoded body is over the server's 1 MB cap (`YourPodsProClient.groupAssignmentsMaxBodyBytes`), so no
    /// request was made. A full replace cannot be split.
    case notSentBodyTooLarge(bytes: Int)
}
