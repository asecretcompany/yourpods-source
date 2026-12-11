import Darwin
import Foundation
import Synchronization

/// Serializes cold launches. An interrupted helper leaves an unlocked file that the
/// receiver ignores. The file provides no authorization to use the socket.
final class FixtureWakeLease: Sendable {
    struct Target: Codable, Equatable, Sendable {
        let executablePath: String
        let codeHash: String
    }

    private struct Record: Codable {
        let target: Target
        let helperPID: Int32
        let issuedAt: TimeInterval
    }

    private static let lifetime: TimeInterval = 10
    private static let maximumRecordBytes = 8192
    private let descriptor: Mutex<Int32?>

    private init(descriptor: Int32) {
        self.descriptor = Mutex(descriptor)
    }

    static func acquire(path: String) throws -> FixtureWakeLease? {
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw AgentTransportError.system(errno) }
        guard isPrivateFile(descriptor) else {
            close(descriptor)
            throw AgentTransportError.invalidConfiguration
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(descriptor)
            if error == EWOULDBLOCK { return nil }
            throw AgentTransportError.system(error)
        }
        guard ftruncate(descriptor, 0) == 0 else {
            let error = errno
            close(descriptor)
            throw AgentTransportError.system(error)
        }
        return FixtureWakeLease(descriptor: descriptor)
    }

    func publish(target: Target, now: TimeInterval, pid: Int32) throws {
        let record = try JSONEncoder().encode(Record(target: target, helperPID: pid, issuedAt: now))
        guard record.count <= Self.maximumRecordBytes else { throw AgentTransportError.invalidConfiguration }
        try descriptor.withLock { descriptor in
            guard let descriptor else { throw AgentTransportError.invalidConfiguration }
            var offset = 0
            while offset < record.count {
                let written = record.withUnsafeBytes {
                    pwrite(descriptor, $0.baseAddress?.advanced(by: offset), $0.count - offset, off_t(offset))
                }
                if written > 0 {
                    offset += written
                } else if written == 0 || errno != EINTR {
                    throw AgentTransportError.system(written == 0 ? EIO : errno)
                }
            }
        }
    }

    static func isActive(
        path: String,
        target: Target,
        now: TimeInterval,
        verifyHelper: (Int32) -> Bool
    ) -> Bool {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard isPrivateFile(descriptor),
              hasExclusiveOwner(descriptor),
              let initial = readRecord(descriptor),
              let record = try? JSONDecoder().decode(Record.self, from: initial),
              record.target == target, record.helperPID > 0,
              (0..<lifetime).contains(now - record.issuedAt),
              verifyHelper(record.helperPID),
              // The verified process may have released the lease while Security
              // was inspecting it. Reject an unlocked or newly replaced record.
              hasExclusiveOwner(descriptor),
              readRecord(descriptor) == initial else { return false }
        return true
    }

    func release() {
        descriptor.withLock { descriptor in
            guard let file = descriptor else { return }
            _ = ftruncate(file, 0)
            close(file)
            descriptor = nil
        }
    }

    deinit {
        release()
    }

    private static func isPrivateFile(_ descriptor: Int32) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
            && info.st_mode & (S_IRWXG | S_IRWXO) == 0
            && info.st_uid == geteuid()
            && info.st_nlink == 1
    }

    private static func hasExclusiveOwner(_ descriptor: Int32) -> Bool {
        if flock(descriptor, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(descriptor, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    private static func readRecord(_ descriptor: Int32) -> Data? {
        var data = Data(count: maximumRecordBytes + 1)
        let count = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        guard (1...maximumRecordBytes).contains(count) else { return nil }
        return Data(data.prefix(count))
    }
}
