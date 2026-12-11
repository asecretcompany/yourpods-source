import Foundation

/// The in-flight state to show at launch.
enum DownloadRehydration {
    static func tasks(records: [String: DownloadRecord], transportTasks: [DownloadTransportTask],
                      downloadedGuids: Set<String>, resumeDataGuids: Set<String>,
                      pendingProtectedGuids: Set<String>) -> [String: DownloadTask] {
        var result: [String: DownloadTask] = [:]
        for task in transportTasks {
            let guid = task.context.guid
            guard result[guid] == nil else { continue }   // the first live task for a GUID is the one rehydrate registers
            let expected = max(task.bytesExpected, 0)      // -1 means the size isn't known
            let progress = expected > 0 ? Double(task.bytesReceived) / Double(expected) : 0
            result[guid] = DownloadTask(guid: guid, url: records[guid]?.audioUrl ?? task.context.originalAudioURL ?? "",
                                        progress: progress, status: .downloading,
                                        bytesWritten: task.bytesReceived, bytesExpected: expected,
                                        session: task.session)
        }
        for (guid, record) in records where result[guid] == nil
            && !downloadedGuids.contains(guid) && !pendingProtectedGuids.contains(guid) {
            if record.isPaused || (resumeDataGuids.contains(guid) && record.failure == nil) {
                result[guid] = DownloadTask(guid: guid, url: record.audioUrl, progress: 0, status: .paused,
                                            session: record.sessionKind)
            } else {
                result[guid] = DownloadTask(guid: guid, url: record.audioUrl, progress: 0, status: .failed,
                                            session: record.sessionKind, failure: record.failure ?? .interrupted)
            }
        }
        return result
    }
}
