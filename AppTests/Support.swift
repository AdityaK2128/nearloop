import Foundation
import Network

/// A stand-in for an engine: listens on this Mac, reads each request with the gateway's own reader, and answers as
/// told.
final class FakeEngine: @unchecked Sendable {
    enum Answer {
        /// A whole answer.
        case reply(Int, String)
        /// An answer in pieces, `gap` seconds apart, as a streamed one comes.
        case stream([String], gap: TimeInterval)
        /// Closes the connection without a word: an engine that crashed before answering.
        case drop
        /// Sends the start of an answer, then closes: one that crashed partway.
        case partial(String)
        /// Never answers; counts the connections the other side closes.
        case hang
        /// Sends these bytes, head and all, as they are, one piece after another.
        case raw([String])
    }

    private(set) var port = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-engine")
    private let lock = NSLock()
    private var answer: Answer
    private var seen: [HTTPRequest] = []
    private var closed = 0
    private var open: [NWConnection] = []

    init(_ answer: Answer) throws {
        self.answer = answer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.open.append(connection) }
            connection.start(queue: self.queue)
            Task { await self.serve(connection) }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let port = listener.port?.rawValue else { throw TestFailure(description: "the fake engine couldn’t listen") }
        self.port = Int(port)
    }

    var requests: [HTTPRequest] { lock.withLock { seen } }
    /// Connections the gateway closed while this engine was still on them (`hang`).
    var closedByGateway: Int { lock.withLock { closed } }
    func answer(_ answer: Answer) { lock.withLock { self.answer = answer } }

    func stop() {
        listener.cancel()
        lock.withLock { open.forEach { $0.cancel() } }
    }

    private func serve(_ connection: NWConnection) async {
        guard let request = try? await HTTPRequest.read(from: connection) else { connection.cancel(); return }
        let answer = lock.withLock { seen.append(request); return self.answer }
        switch answer {
        case .reply(let status, let body):
            let head = "HTTP/1.1 \(status) Answer\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            try? await connection.write(Data((head + body).utf8))
            await finish(connection)
        case .stream(let pieces, let gap):
            try? await connection.write(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n".utf8))
            for piece in pieces {
                try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
                try? await connection.write(Data(piece.utf8))
            }
            await finish(connection)
        case .raw(let pieces):
            for piece in pieces { try? await connection.write(Data(piece.utf8)) }
            await finish(connection)
        case .drop:
            connection.forceCancel()
        case .partial(let text):
            try? await connection.write(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n\(text)".utf8))
            try? await Task.sleep(nanoseconds: 100_000_000)
            connection.forceCancel()
        case .hang:
            await untilClosed(connection)
            lock.withLock { closed += 1 }
        }
    }

    /// Ends the answer as an engine does after one request (Connection: close): closes its side, then waits for the
    /// gateway to close its own.
    private func finish(_ connection: NWConnection) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in done.resume() })
        }
        await untilClosed(connection)
    }

    /// Waits for the other side to close the connection, then closes this one.
    private func untilClosed(_ connection: NWConnection) async {
        while true {
            guard let (_, finished) = try? await connection.receiveSome(), !finished else { break }
        }
        connection.cancel()
    }
}

/// The app's side of the gateway in a test: what ServerController does, set by hand.
@MainActor
final class FakeHost: GatewayHost {
    var engineAddress: Int?
    var thinkingLevel: String?
    /// The server's key; empty when it needs none.
    var key = ""
    var models: Data?
    var routes: [String: ModelRoute] = [:]
    /// What `load` does: waits until the gateway answers nothing, then serves `loadID` on `loadPort`.
    weak var gateway: Gateway?
    var loadPort: Int?
    var loadID = "loaded-id"
    var loads: [String] = []
    private var switching: Task<String, Error>?
    /// A restart under way, set by a test: it ends with the new engine's port, or nil.
    var restart: Task<Int?, Never>?
    /// How long a request that found the engine gone waits for a restart to begin.
    var restartGrace: TimeInterval = 0.5
    var restartAsked = 0

    var switchingModel: Bool { switching != nil || restart != nil }
    var repairsToolCalls = true
    /// Each answer's tool-call report, as the gateway sends it.
    var toolReports: [ToolCallMender.Report] = []
    func noteToolCalls(_ report: ToolCallMender.Report) { toolReports.append(report) }

    func settled() async {
        while true {
            if let switching { _ = try? await switching.value; continue }
            if let restart { _ = await restart.value; continue }
            return
        }
    }

    func authorized(_ key: String?) -> Bool { self.key.isEmpty || key == self.key }
    func modelList(key: String?) async -> Data? { models }
    func route(_ name: String, key: String?, local: Bool) -> ModelRoute { routes[name] ?? .forward }

    func load(onRequest model: LocalModel) async throws -> String {
        await settled()
        loads.append(model.name)
        let task = Task { () throws -> String in
            defer { switching = nil }
            if let gateway { _ = await gateway.waitUntilIdle(seconds: 10) }
            try await Task.sleep(nanoseconds: 200_000_000)
            engineAddress = loadPort
            return loadID
        }
        switching = task
        return try await task.value
    }

    func engineAfterRestart() async -> Int? {
        restartAsked += 1
        let deadline = Date().addingTimeInterval(restartGrace)
        while restart == nil, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard let restart, let port = await restart.value else { return nil }
        return port
    }

    /// Starts a restart that brings `engine` up after `delay`, as ServerController's does.
    func restart(to engine: FakeEngine, after delay: TimeInterval) {
        restart = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            engineAddress = engine.port
            restart = nil
            return engine.port
        }
    }
}

/// What came back for a request.
struct Reply {
    var status = 0
    var head = ""
    var body = Data()
    /// When each piece of it arrived, after the request was sent.
    var arrivals: [TimeInterval] = []
    var text: String { String(decoding: body, as: UTF8.self) }
    var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
    var errorType: String? { (json?["error"] as? [String: Any])?["type"] as? String }
}

/// A request as an app writes it.
func httpRequest(_ method: String = "POST", _ path: String = "/v1/chat/completions", json: [String: Any]? = nil,
                 body: Data? = nil, headers: [String: String] = [:], host: String = "127.0.0.1") -> Data {
    let content = body ?? json.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
    var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host)"]
    lines += headers.map { "\($0.key): \($0.value)" }
    if let content {
        if headers["Content-Type"] == nil { lines.append("Content-Type: application/json") }
        if headers["Transfer-Encoding"] == nil { lines.append("Content-Length: \(content.count)") }
    }
    var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    if let content { data.append(content) }
    return data
}

/// Sends `raw` to the gateway on `port` and reads the reply until the gateway closes the connection. `leaveAfter`:
/// the app goes away that long after sending, as one that gave up.
func send(_ raw: Data, to port: Int, leaveAfter: TimeInterval? = nil, timeout: TimeInterval = 20) async throws -> Reply {
    let queue = DispatchQueue(label: "test-client")
    let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
    try await connection.open(on: queue)
    defer { connection.cancel() }
    try await connection.write(raw)
    let sent = Date()
    if let leaveAfter {
        try await Task.sleep(nanoseconds: UInt64(leaveAfter * 1_000_000_000))
        connection.forceCancel()
        return Reply()
    }
    var buffer = Data()
    var arrivals: [TimeInterval] = []
    while Date().timeIntervalSince(sent) < timeout {
        guard let (data, finished) = try? await connection.receiveSome() else { break }
        if let data, !data.isEmpty { buffer.append(data); arrivals.append(Date().timeIntervalSince(sent)) }
        if finished { break }
    }
    var reply = Reply(arrivals: arrivals)
    if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
        reply.head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        reply.body = Data(buffer[end.upperBound...])
        let first = reply.head.split(separator: " ", maxSplits: 2)
        if first.count >= 2 { reply.status = Int(first[1]) ?? 0 }
    } else {
        reply.body = buffer
    }
    return reply
}

/// A port nothing listens on now, outside the range macOS hands out for outgoing connections (49152 and up), so
/// no connection a test makes takes it meanwhile.
func unusedPort() throws -> Int {
    for _ in 0..<50 {
        let port = Int.random(in: 20_000..<45_000)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        close(fd)
        if bound { return port }
    }
    throw TestFailure(description: "no free port")
}

/// A gateway on a free port, with a fake host, for one test.
@MainActor
func makeGateway(_ host: FakeHost) throws -> Gateway {
    var failure: Error = TestFailure(description: "no gateway")
    for _ in 0..<10 {
        do {
            let gateway = try Gateway(port: try unusedPort(), network: false, host: host)
            host.gateway = gateway
            return gateway
        } catch { failure = error }
    }
    throw failure
}

/// A Library model, as a test needs one.
func testModel(_ name: String, path: String? = nil) -> LocalModel {
    LocalModel(id: "\(name)-id", name: name, path: path ?? "/models/\(name)", folder: "/models", library: "/models")
}
