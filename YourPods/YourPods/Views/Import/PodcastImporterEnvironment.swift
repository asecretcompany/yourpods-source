// YourPods/YourPods/Views/Import/PodcastImporterEnvironment.swift
import SwiftUI

/// The importer, for the views that open it (P11). Optional with a nil default, so a missing injection reads nil
/// and never traps; the same pattern as `\.episodeDragStore`.
private struct PodcastImporterKey: EnvironmentKey {
    static let defaultValue: PodcastImporter? = nil
}

extension EnvironmentValues {
    var podcastImporter: PodcastImporter? {
        get { self[PodcastImporterKey.self] }
        set { self[PodcastImporterKey.self] = newValue }
    }
}
