import Darwin
import Foundation

/// The app publishes only its lock state, build and eligible connection verifiers.
/// The helper treats this projection as a launch hint, never as the app's live grant.
public struct AgentLaunchSnapshotFile: Sendable {
    private static let limit = 65_536
    let url: URL

    public func permits(_ credential: AgentCredential?, currentBuild: String) -> Bool {
        guard let credential,
              let snapshot = try? withDirectory({ directory in
                  try readSnapshot(in: directory)
              }) else { return false }
        return snapshot.permits(credential, currentBuild: currentBuild)
    }

    public func publish(_ snapshot: AgentLaunchSnapshot) throws {
        let contents = try JSONEncoder().encode(snapshot)
        guard contents.count <= Self.limit else { throw AgentTransportError.invalidFrame }
        try withDirectory { directory in
            let temporary = ".agent-launch-" + UUID().uuidString
            let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard file >= 0 else { throw AgentTransportError.system(errno) }
            defer {
                close(file)
                unlinkat(directory, temporary, 0)
            }
            try contents.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.write(file, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written == 0 || errno != EINTR {
                        throw AgentTransportError.system(written == 0 ? EIO : errno)
                    }
                }
            }
            guard fsync(file) == 0,
                  renameat(directory, temporary, directory, url.lastPathComponent) == 0 else {
                throw AgentTransportError.system(errno)
            }
        }
    }

    public func withdraw() throws {
        try withDirectory { directory in
            guard unlinkat(directory, url.lastPathComponent, 0) == 0 || errno == ENOENT else {
                throw AgentTransportError.system(errno)
            }
        }
    }

    private func readSnapshot(in directory: Int32) throws -> AgentLaunchSnapshot {
        let file = openat(directory, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { throw AgentTransportError.system(errno) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & (S_IRWXG | S_IRWXO) == 0,
              (1...off_t(Self.limit)).contains(info.st_size) else {
            throw AgentTransportError.invalidConfiguration
        }
        var contents = Data(count: Self.limit + 1)
        let count = try contents.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let read = Darwin.read(file, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                if read > 0 {
                    offset += read
                } else if read == 0 {
                    break
                } else if errno != EINTR {
                    throw AgentTransportError.system(errno)
                }
            }
            return offset
        }
        guard (1...Self.limit).contains(count) else { throw AgentTransportError.invalidFrame }
        return try JSONDecoder().decode(AgentLaunchSnapshot.self, from: contents.prefix(count))
    }

    private func withDirectory<Result>(_ operation: (Int32) throws -> Result) throws -> Result {
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw AgentTransportError.system(errno) }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid() else {
            throw AgentTransportError.invalidConfiguration
        }
        return try operation(directory)
    }
}
