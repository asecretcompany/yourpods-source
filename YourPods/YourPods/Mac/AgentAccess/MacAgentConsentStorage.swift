import Darwin
import Foundation
import YourPodsAgentKit

/// App-private. Pairing labels and profile incarnations are never published to the helper.
struct MacAgentConsentDocument: Codable {
    var version = 1
    var policy = AgentAccessState()
    var incarnations: [String: UUID] = [:]
}

struct MacAgentConsentStorage {
    let load: () throws -> MacAgentConsentDocument
    let save: (MacAgentConsentDocument) throws -> Void

    static func supportDirectory() throws -> URL {
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw MacAgentConnectionError.storageUnavailable
        }
        return root.appendingPathComponent("YourPods/AgentAccess", isDirectory: true)
    }

    static func privateFile(in directory: URL, initialFixtureURL: URL? = nil) -> Self {
        let url = directory.appendingPathComponent("consent-v1.json")
        return .init(load: {
            if let document = try read(url) { return document }
            guard let initialFixtureURL else { return MacAgentConsentDocument() }
            let file = try FileHandle(forReadingFrom: initialFixtureURL)
            defer { try? file.close() }
            guard let bytes = try file.read(upToCount: maximumBytes + 1), bytes.count <= maximumBytes else {
                throw MacAgentConnectionError.storageUnavailable
            }
            let document = try decode(bytes)
            try write(document, to: url)
            return document
        }, save: { try write($0, to: url) })
    }

    private static let maximumBytes = 512 * 1024

    private static func read(_ url: URL) throws -> MacAgentConsentDocument? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd == -1, errno == ENOENT { return nil }
        guard fd >= 0 else { throw MacAgentConnectionError.storageUnavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), (info.st_mode & 0o777) == 0o600,
              info.st_size <= maximumBytes,
              let bytes = try file.read(upToCount: maximumBytes + 1), bytes.count <= maximumBytes
        else { throw MacAgentConnectionError.storageUnavailable }
        return try decode(bytes)
    }

    private static func decode(_ bytes: Data) throws -> MacAgentConsentDocument {
        let document = try JSONDecoder().decode(MacAgentConsentDocument.self, from: bytes)
        guard document.version == 1 else { throw MacAgentConnectionError.storageUnavailable }
        return document
    }

    private static func write(_ document: MacAgentConsentDocument, to url: URL) throws {
        let bytes = try JSONEncoder().encode(document)
        guard bytes.count <= maximumBytes else { throw MacAgentConnectionError.storageUnavailable }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let staged = directory.appendingPathComponent(UUID().uuidString)
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MacAgentConnectionError.storageUnavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? file.close()
            _ = unlink(staged.path)
        }
        guard fchmod(fd, 0o600) == 0 else { throw MacAgentConnectionError.storageUnavailable }
        try file.write(contentsOf: bytes)
        guard fsync(fd) == 0, rename(staged.path, url.path) == 0 else {
            throw MacAgentConnectionError.storageUnavailable
        }
    }
}
