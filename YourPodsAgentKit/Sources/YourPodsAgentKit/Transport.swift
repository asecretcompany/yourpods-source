import Darwin
import Dispatch
import Foundation
import Synchronization

public struct AgentNowPlaying: Codable, Equatable, Sendable {
    public var episode: String?

    public init(episode: String?) {
        self.episode = episode
    }
}

enum AgentWireRequest: Codable, Sendable {
    case readiness
    case getNowPlaying
    case authorized(AgentWireOperation)
}

public enum AgentRequest: String, Codable, Sendable {
    case readiness
    case getNowPlaying
}

public enum AgentResponse: Codable, Equatable, Sendable {
    case ready
    case nowPlaying(AgentNowPlaying)
    case unavailable
    case operation(AgentOperationResult)
}

public enum AgentTransportError: Error, Equatable, Sendable {
    case invalidConfiguration
    case listenerInUse
    case peerRejected
    case noListener
    case disconnected
    case timeout
    case invalidFrame
    case handoffUncertain
    case system(Int32)
}

struct SocketEndpoint: Sendable {
    let path: String
    let authenticate: @Sendable (Int32) throws -> Void

    init(path: String, authenticate: @escaping @Sendable (Int32) throws -> Void = { _ in }) throws {
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < capacity else {
            throw AgentTransportError.invalidConfiguration
        }
        self.path = path
        self.authenticate = authenticate
    }

    func address<T>(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (offset, byte) in path.utf8.enumerated() {
                buffer[offset] = byte
            }
        }
        let addressLength = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation($0, addressLength)
            }
        }
    }
}

public final class AgentSocketListener: Sendable {
    private let endpoint: SocketEndpoint
    private let handler: @Sendable (AgentWireRequest, ContinuousClock.Instant) async -> AgentResponse
    private let worker = Mutex<AcceptWorker?>(nil)
    private let budget = HandlerBudget()

    init(endpoint: SocketEndpoint, wireHandler: @escaping @Sendable (AgentWireRequest, ContinuousClock.Instant) async -> AgentResponse) {
        self.endpoint = endpoint
        handler = wireHandler
    }

    convenience init(endpoint: SocketEndpoint, handler: @escaping @Sendable (AgentRequest) async -> AgentResponse) {
        self.init(endpoint: endpoint) { request, _ in
            switch request {
            case .readiness: await handler(.readiness)
            case .getNowPlaying: await handler(.getNowPlaying)
            case .authorized: .unavailable
            }
        }
    }

    public convenience init(configuration: AgentTransportConfiguration, handler: @escaping @Sendable (AgentRequest) async -> AgentResponse) {
        self.init(endpoint: configuration.endpoint, handler: handler)
    }

    public func start() throws {
        try worker.withLock { worker in
            guard worker == nil else { throw AgentTransportError.listenerInUse }
            let lock = try acquireListenerLock(endpoint.path + ".lock")
            do {
                let listener = try openListener(endpoint)
                let newWorker = AcceptWorker(listener: listener, lock: lock, endpoint: endpoint, budget: budget, handler: handler)
                worker = newWorker
                newWorker.start()
            } catch {
                close(lock)
                throw error
            }
        }
    }

    public func stop() {
        worker.withLock { worker in
            worker?.stop()
            worker = nil
        }
    }

    deinit {
        stop()
    }
}

/// Source control and the active socket task are touched only on the private serial queue.
/// The cancellation handler owns descriptor, path and lock cleanup.
private final class AcceptWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "YourPodsAgentKit.accept")
    private let source: any DispatchSourceRead
    private let stopped = DispatchGroup()
    private let listener: Int32
    private let endpoint: SocketEndpoint
    private let budget: HandlerBudget
    private let handler: @Sendable (AgentWireRequest, ContinuousClock.Instant) async -> AgentResponse
    private var active: Task<Void, Never>?
    private var stopping = false

    init(listener: Int32, lock: Int32, endpoint: SocketEndpoint, budget: HandlerBudget,
         handler: @escaping @Sendable (AgentWireRequest, ContinuousClock.Instant) async -> AgentResponse) {
        self.listener = listener
        self.endpoint = endpoint
        self.budget = budget
        self.handler = handler
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        let stopped = self.stopped
        stopped.enter()
        source.setCancelHandler {
            close(listener)
            unlink(endpoint.path)
            close(lock)
            stopped.leave()
        }
        source.setEventHandler { [weak self] in
            self?.acceptConnection()
        }
    }

    func start() {
        source.activate()
    }

    func stop() {
        queue.async { self.requestStop() }
        stopped.wait()
    }

    private func requestStop() {
        guard !stopping else { return }
        stopping = true
        source.cancel()
        if let active {
            active.cancel()
            source.resume()
        }
    }

    private func acceptConnection() {
        guard !stopping, active == nil else { return }
        let client = accept(listener, nil, nil)
        guard client >= 0 else {
            if errno != EAGAIN && errno != EINTR { requestStop() }
            return
        }

        // One authenticated connection at a time. Suspend the source rather than
        // spinning if further clients arrive before the active read ends.
        source.suspend()
        active = Task.detached(priority: .utility) { [self] in
            await serve(client, endpoint: endpoint, budget: budget, handler: handler)
            queue.async { [self] in
                active = nil
                if !stopping { source.resume() }
            }
        }
    }
}

/// An interrupted handler is asked to cancel. Cap handlers that fail to cooperate while
/// letting subsequent independent connections proceed when slots are still available.
private final class HandlerBudget: Sendable {
    private let active = Mutex(0)

    func take() -> Bool {
        active.withLock { count in
            guard count < 4 else { return false }
            count += 1
            return true
        }
    }

    func release() {
        active.withLock { $0 -= 1 }
    }
}

private func serve(
    _ socket: Int32,
    endpoint: SocketEndpoint,
    budget: HandlerBudget,
    handler: @Sendable @escaping (AgentWireRequest, ContinuousClock.Instant) async -> AgentResponse
) async {
    defer { close(socket) }
    do {
        try configureSocket(socket)
        try endpoint.authenticate(socket)
        let frameDeadline = ContinuousClock.now + .seconds(2)
        let request = try await readFrame(AgentWireRequest.self, from: socket, limit: maximumRequestBytes, deadline: frameDeadline)
        // Keep each accepted read bounded. Authorized native actions can await an
        // existing player transition within the client's single ten-second budget.
        let deadline: ContinuousClock.Instant
        switch request {
        case .authorized: deadline = .now + .seconds(8)
        case .readiness, .getNowPlaying: deadline = frameDeadline
        }
        try Task.checkCancellation()
        guard budget.take() else {
            let response: AgentResponse
            switch request {
            case .authorized: response = .operation(.failure(.notReady))
            case .readiness, .getNowPlaying: response = .unavailable
            }
            try await writeFrame(response, to: socket, limit: maximumResponseBytes, deadline: deadline)
            return
        }
        let completion = Mutex<AgentResponse?>(nil)
        let response = Task.detached(priority: .utility) {
            defer { budget.release() }
            guard !Task.isCancelled else { return }
            let value = await handler(request, deadline)
            completion.withLock { $0 = value }
        }
        defer { response.cancel() }
        while true {
            try checkDeadline(deadline)
            if let value = completion.withLock({ $0 }) {
                try await writeFrame(value, to: socket, limit: maximumResponseBytes, deadline: deadline)
                return
            }
            // Each connection carries one request. Detect EOF or a second frame
            // while waiting so a disconnected caller does not tie up the listener.
            var byte: UInt8 = 0
            let received = Darwin.recv(socket, &byte, 1, MSG_PEEK)
            let error = errno
            if received > 0 { throw AgentTransportError.invalidFrame }
            try await waitForIO(received, error: error)
        }
    } catch {
        return
    }
}

struct SocketClient: Sendable {
    let endpoint: SocketEndpoint

    func request(_ request: AgentRequest, timeout: Duration = .seconds(1)) async throws -> AgentResponse {
        try await self.request(request, deadline: .now + timeout)
    }

    func request(_ request: AgentRequest, deadline: ContinuousClock.Instant) async throws -> AgentResponse {
        try await exchange(deadline: deadline, distinguishHandoff: false) {
            switch request {
            case .readiness: .readiness
            case .getNowPlaying: .getNowPlaying
            }
        }
    }

    func exchange(
        deadline: ContinuousClock.Instant,
        distinguishHandoff: Bool = true,
        requestAfterAuthentication: () throws -> AgentWireRequest
    ) async throws -> AgentResponse {
        try checkDeadline(deadline)
        let socket = try createSocket()
        defer { close(socket) }
        if endpoint.address({ Darwin.connect(socket, $0, $1) }) < 0 {
            let error = errno
            switch error {
            case ENOENT, ECONNREFUSED:
                throw AgentTransportError.noListener
            case EINPROGRESS, EAGAIN:
                try await waitForConnection(socket, deadline: deadline)
            default:
                throw AgentTransportError.system(error)
            }
        }
        try endpoint.authenticate(socket)
        try checkDeadline(deadline)
        let frame = try encodeFrame(requestAfterAuthentication(), limit: maximumRequestBytes)
        try checkDeadline(deadline)
        do {
            try await writeBytes(frame, to: socket, deadline: deadline)
            return try await readFrame(AgentResponse.self, from: socket, limit: maximumResponseBytes, deadline: deadline)
        } catch {
            if distinguishHandoff { throw AgentTransportError.handoffUncertain }
            throw error
        }
    }
}

private func waitForConnection(_ socket: Int32, deadline: ContinuousClock.Instant) async throws {
    var event = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
    while true {
        try checkDeadline(deadline)
        let result = poll(&event, 1, 0)
        if result > 0 {
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
                throw AgentTransportError.system(errno)
            }
            guard error == 0 else { throw AgentTransportError.system(error) }
            return
        }
        if result < 0 && errno != EINTR { throw AgentTransportError.system(errno) }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func acquireListenerLock(_ path: String) throws -> Int32 {
    let descriptor = open(path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw AgentTransportError.system(errno) }
    var info = stat()
    let valid = fstat(descriptor, &info) == 0
        && info.st_mode & S_IFMT == S_IFREG
        && info.st_mode & (S_IRWXG | S_IRWXO) == 0
        && info.st_uid == geteuid()
    guard valid, flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        close(descriptor)
        throw AgentTransportError.listenerInUse
    }
    return descriptor
}

private func openListener(_ endpoint: SocketEndpoint) throws -> Int32 {
    var info = stat()
    if lstat(endpoint.path, &info) == 0 {
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else {
            throw AgentTransportError.listenerInUse
        }
        // The lock excludes this install's listener. An unknown listener may have
        // bound without our lock. Never remove an address that can still be reached.
        let probe = try createSocket()
        defer { close(probe) }
        let result = endpoint.address { Darwin.connect(probe, $0, $1) }
        guard result < 0, errno == ECONNREFUSED else { throw AgentTransportError.listenerInUse }
        guard unlink(endpoint.path) == 0 else { throw AgentTransportError.system(errno) }
    } else if errno != ENOENT {
        throw AgentTransportError.system(errno)
    }
    let socket = try createSocket()
    guard endpoint.address({ bind(socket, $0, $1) }) == 0 else {
        let error = errno
        close(socket)
        throw AgentTransportError.system(error)
    }
    guard chmod(endpoint.path, S_IRUSR | S_IWUSR) == 0, listen(socket, 8) == 0 else {
        let error = errno
        close(socket)
        unlink(endpoint.path)
        throw AgentTransportError.system(error)
    }
    return socket
}

private func configureSocket(_ socket: Int32) throws {
    var suppressSignal: Int32 = 1
    guard fcntl(socket, F_SETFL, O_NONBLOCK) != -1,
          fcntl(socket, F_SETFD, FD_CLOEXEC) != -1,
          setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &suppressSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
        throw AgentTransportError.system(errno)
    }
}

private func createSocket() throws -> Int32 {
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard socket >= 0 else { throw AgentTransportError.system(errno) }
    do {
        try configureSocket(socket)
        return socket
    } catch {
        close(socket)
        throw error
    }
}

private let maximumRequestBytes = 16_384
// A discovery schema or bounded page of 50 tool records can exceed the request cap.
private let maximumResponseBytes = 262_144

private func encodeFrame<Value: Encodable>(_ value: Value, limit: Int) throws -> Data {
    let body = try JSONEncoder().encode(value)
    guard body.count <= limit else { throw AgentTransportError.invalidFrame }
    var size = UInt32(body.count).bigEndian
    var frame = withUnsafeBytes(of: &size) { Data($0) }
    frame.append(body)
    return frame
}

private func writeFrame<Value: Encodable>(
    _ value: Value, to socket: Int32, limit: Int, deadline: ContinuousClock.Instant
) async throws {
    try await writeBytes(encodeFrame(value, limit: limit), to: socket, deadline: deadline)
}

private func writeBytes(_ frame: Data, to socket: Int32, deadline: ContinuousClock.Instant) async throws {
    var offset = 0
    while offset < frame.count {
        try checkDeadline(deadline)
        let written = frame.withUnsafeBytes {
            Darwin.send(socket, $0.baseAddress?.advanced(by: offset), $0.count - offset, 0)
        }
        if written > 0 {
            offset += written
        } else {
            try await waitForIO(written, error: errno)
        }
    }
}

private func readFrame<Value: Decodable>(
    _ type: Value.Type, from socket: Int32, limit: Int, deadline: ContinuousClock.Instant
) async throws -> Value {
    let header = try await readBytes(4, from: socket, deadline: deadline)
    let size = header.reduce(0) { ($0 << 8) | Int($1) }
    guard (1...limit).contains(size) else {
        throw AgentTransportError.invalidFrame
    }
    let body = try await readBytes(size, from: socket, deadline: deadline)
    return try JSONDecoder().decode(type, from: body)
}

private func readBytes(_ size: Int, from socket: Int32, deadline: ContinuousClock.Instant) async throws -> Data {
    var buffer = Data(count: size)
    var offset = 0
    while offset < size {
        try checkDeadline(deadline)
        let received = buffer.withUnsafeMutableBytes {
            Darwin.recv(socket, $0.baseAddress?.advanced(by: offset), $0.count - offset, 0)
        }
        if received > 0 {
            offset += received
        } else {
            try await waitForIO(received, error: errno)
        }
    }
    return buffer
}

private func waitForIO(_ count: Int, error: Int32) async throws {
    if count == 0 { throw AgentTransportError.disconnected }
    if error != EAGAIN && error != EINTR { throw AgentTransportError.system(error) }
    try await Task.sleep(for: .milliseconds(10))
}

private func checkDeadline(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw AgentTransportError.timeout }
}
