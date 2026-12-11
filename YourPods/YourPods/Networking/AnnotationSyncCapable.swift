// ─── AnnotationSyncCapable ────────────────────────────────────────────────
// Thin protocol enabling push-then-pull annotation sync without coupling
// ProSyncOrchestrator to the concrete YourPodsProClient actor.
//
// Implemented by:
//   - YourPodsProClient (production)
//   - FakeAnnotationSyncClient (tests)
// ─────────────────────────────────────────────────────────────────────────

/// Capability interface for the two annotation sync network calls.
///
/// Conforming types implement push (`syncAnnotations`) and pull
/// (`pullAnnotations`) so `ProSyncOrchestrator.syncAnnotations` can run the
/// step — and be tested for its cancellation gate — without depending on the
/// concrete `YourPodsProClient` actor.
protocol AnnotationSyncCapable: Sendable {
    /// Push dirty annotations. The response carries full annotation state.
    func syncAnnotations(_ items: [SyncAnnotationItem]) async throws -> AnnotationSyncResponse

    /// Pull annotation changes since the given cursor (`nil` = full sync).
    func pullAnnotations(since: String?) async throws -> AnnotationSyncResponse
}
