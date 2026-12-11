import Foundation
@testable import YourPods

// Concurrency-safety: all mutable transport records are protected by the lock;
// each fixture uses a unique hostname and reads only its own requests.
final class TranscriptHTTPRecords: @unchecked Sendable {
    struct Entry { let host: String; let path: String; let body: Data }
    private let lock = NSLock()
    private var records: [Entry] = []
    func append(_ value: Entry) { lock.withLock { records.append(value) } }
    func take(host: String, path: String) -> [Data] {
        lock.withLock {
            let matching = records.filter { $0.host == host && $0.path == path }.map(\.body)
            records.removeAll { $0.host == host && $0.path == path }
            return matching
        }
    }
}

final class TranscriptWireProtocol: URLProtocol {
    static let records = TranscriptHTTPRecords()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
        }
        Self.records.append(.init(host: url.host ?? "", path: url.path, body: body))
        let reply: String
        if url.path.hasSuffix("/queue/sync") || url.path.hasSuffix("/queue") {
            reply = #"{"queue":[],"version":1}"#
        } else if url.path.hasSuffix("/playback/current") {
            reply = #"{"state":null}"#
        } else { reply = #"{"states":[],"timestamp":"fixture-token"}"# }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// Concurrency-safety: this authentication stand-in is immutable and stateless.
final class TranscriptFixtureAuth: AuthProvider, @unchecked Sendable {
    var isAuthenticated: Bool { true }
    var currentUserEmail: String? { "fixture@example.invalid" }
    func signIn(email: String, password: String) async throws -> String { "fixture-token" }
    func createUser(email: String, password: String) async throws -> String { "fixture-token" }
    func getValidToken() async throws -> String { "fixture-token" }
    func signOut() async {}
}
