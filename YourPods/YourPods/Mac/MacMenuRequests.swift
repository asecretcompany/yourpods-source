// YourPods/YourPods/Mac/MacMenuRequests.swift
import Foundation
import Observation

/// What the menu bar asks of the main window. The File menu's OPML panels are presented by the
/// window, not by the menu. There is one main window, so there is one instance.
@MainActor
@Observable
final class MacMenuRequests {
    static let shared = MacMenuRequests()

    /// File › Import Podcasts… sets this; the window's file panel clears it.
    var isImportingOPML = false

    /// File › Export OPML… sets this to the written file; the window's save panel clears it.
    var opmlExportURL: URL?

    /// Episode › Export as Markdown… sets this to the focused episode; the window presents the export sheet and clears it.
    var exportEpisode: EpisodeSheetItem?
}
