import Foundation
import Network

/// Nearloop's front door on the server's port. Apps connect here and every request goes on to the engine, which
/// listens on another port of this Mac only. Nearloop answers one request itself and looks at one more:
/// GET /v1/models lists the loaded model and every other one in the Library, and a request naming one of those
/// loads it first (`ServerController.route`). Everything else passes through unchanged, streams included, so each
/// engine's own endpoints keep working. Network access is this listener's: on every address when the model was
/// loaded with Allow Network Access, else on this Mac only. When the engine crashes or gets stuck, Nearloop restarts it
/// (`ServerController.restart`) while this keeps listening: requests wait for the new engine, and one the old engine
/// went away from before answering goes to the new one.
final class Gateway: @unchecked Sendable {
    /// Sent by Nearloop's own chats, which set their thinking themselves: Home's thinking level (for the agents and
    /// other apps) leaves their requests as they are. Not passed on to the engine.
    static let ownThinkingHeader = "X-Nearloop-Thinking"

    let port: Int
    let network: Bool
    private let host: any GatewayHost
    private let listener: NWListener
    private let queue = DispatchQueue(label: "nearloop.gateway")
    private let lock = NSLock()
    /// Requests being answered by the engine now.
    private var active = 0
    private var sent: UInt64 = 0

    /// Starts listening; throws when the port can't be had.
    init(port: Int, network: Bool, host: any GatewayHost) throws {
        self.port = port
        self.network = network
        self.host = host
        guard let number = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw Kapitsa.Failure(errorDescription: "Port \(port) isn’t a valid port.")
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if network {
            listener = try NWListener(using: parameters, on: number)
        } else {
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: number)
            listener = try NWListener(using: parameters)
        }
        let started = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: outcome.set(nil); started.signal()
            case .failed(let error), .waiting(let error): outcome.set(error); started.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            Task { await self.serve(connection) }
        }
        listener.start(queue: queue)
        if started.wait(timeout: .now() + 5) == .timedOut || outcome.error != nil {
            listener.cancel()
            let reason = outcome.error.map { ": \($0.localizedDescription)" } ?? ""
            throw Kapitsa.Failure(errorDescription: "Nearloop couldn’t listen on port \(port)\(reason). Free the port or change it in Settings › Server.")
        }
    }

    /// Stops listening, and waits a moment for the port to be released so a model loaded next can have it.
    func stop() {
        let done = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in if case .cancelled = state { done.signal() } }
        listener.cancel()
        _ = done.wait(timeout: .now() + 2)
    }

    /// Waits until no request is being answered, up to `seconds`; false when one still is.
    func waitUntilIdle(seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if count(0) == 0 { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return count(0) == 0
    }

    /// Requests being answered now.
    var activeRequests: Int { count(0) }

    /// Bytes passed from the engine to apps so far: a sign the engine is working (`FreezeWatch`).
    var sentBytes: UInt64 { lock.withLock { sent } }

    /// Counts a request as being answered once no switch is under way. A switch that began just before it was
    /// counted may already have found nothing being answered, so it then stops counting, waits for that switch, and
    /// tries again.
    private func admit(_ controller: any GatewayHost) async {
        while true {
            await controller.settled()
            count(1)
            if await !controller.switchingModel { return }
            count(-1)
        }
    }

    @discardableResult
    private func count(_ change: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        active += change
        return active
    }

    // MARK: - One connection

    private func serve(_ app: NWConnection) async {
        defer { app.cancel() }
        let network = network, controller = host
        guard var request = try? await HTTPRequest.read(from: app, limit: { head in
            // A large body is read only from an app with the key, and kept to this Mac, one naming it.
            if !network, !(head.header("Host").map(HTTPRequest.isLocal(host:)) ?? true) { return 0 }
            return await controller.authorized(head.apiKey) ? HTTPRequest.bodyLimit : HTTPRequest.unprovenLimit
        }) else { return }
        // A page in a browser on this Mac can reach the server by pointing a site of its own at this Mac (DNS
        // rebinding); its requests then name that site, not this Mac. Kept to this Mac, only this Mac's own names
        // are answered, as the engines do. Shared, such a request is one from another computer: it gets no more
        // than the network does (`route`'s `local`).
        let host = request.header("Host")
        let namesThisMac = host.map(HTTPRequest.isLocal(host:)) ?? true
        if !network, !namesThisMac {
            try? await app.reply(403, json: Self.error("Host \(host ?? "") is not allowed: Nearloop answers on this Mac only. Turn on Settings › Server › Allow Network Access to reach it from other computers.", type: "forbidden"))
            return
        }
        if request.refused {
            try? await app.reply(401, json: Self.error("Incorrect API key: Nearloop needs the key set in Settings › Server.", type: "authentication_error"))
            return
        }
        let path = String(request.target.split(separator: "?", maxSplits: 1).first ?? "")
        let key = request.apiKey
        // A switch under way finishes first, so this request goes to the model the switch leaves loaded; from then
        // on it counts as answered, so a switch another request starts waits for it.
        await admit(controller)
        var counted = true
        defer { if counted { count(-1) } }

        if request.method == "GET", path == "/v1/models", let list = await controller.modelList(key: key) {
            try? await app.reply(200, json: list)
            return
        }
        if request.method == "POST", !request.chunked, let asked = request.modelName {
            switch await controller.route(asked, key: key, local: app.isLoopback && namesThisMac) {
            case .forward: break
            case .rename(let id): request.rename(to: id)
            case .load(let model):
                // The switch waits for the requests being answered, which this one isn't while it waits for it.
                count(-1)
                counted = false
                do {
                    request.rename(to: try await controller.load(onRequest: model))
                } catch {
                    try? await app.reply(503, json: Self.error(error.localizedDescription, type: "model_not_loaded"), retryAfter: 30)
                    return
                }
                await admit(controller)
                counted = true
            }
        }
        let ownThinking = request.header(Self.ownThinkingHeader) != nil
        request.headers.removeAll { $0.name.caseInsensitiveCompare(Self.ownThinkingHeader) == .orderedSame }
        if request.method == "POST", !request.chunked, !ownThinking, HTTPRequest.thinkingPaths.contains(path),
           let level = await controller.thinkingLevel {
            request.setThinking(level, path: path)
        }
        guard let enginePort = await controller.engineAddress else {
            try? await app.reply(503, json: Self.error("No model is loaded in Nearloop.", type: "no_model_loaded"), retryAfter: 30)
            return
        }
        await forward(request, from: app, to: enginePort)
    }

    /// Sends the request to the engine and its answer back as it comes, until the engine finishes or the app leaves.
    /// When the engine goes away before any of its answer reached the app (it crashed, or was stuck and ended), a
    /// request whose whole body is at hand goes once more, to the engine Nearloop starts in its place.
    private func forward(_ request: HTTPRequest, from app: NWConnection, to enginePort: Int) async {
        let again = !request.chunked
        // A request offering tools has the calls in its answer mended on the way (`ToolCallMender`), one mender to
        // each answer the engine gives it.
        let path = String(request.target.split(separator: "?", maxSplits: 1).first ?? "")
        let repairs = await host.repairsToolCalls
        let mends = repairs && request.method == "POST" && !request.chunked && ToolCallMender.api(for: path) != nil
        let agent = SessionLog.product(ofUserAgent: request.header("User-Agent"))
        let mender = { () -> ToolCallMender? in
            guard mends, let mender = ToolCallMender(path: path, body: request.body) else { return nil }
            mender.agent = agent
            return mender
        }
        let first: NWConnection
        do {
            first = try await connect(request, to: enginePort)
        } catch {
            guard again, let port = await host.engineAfterRestart(), let engine = try? await connect(request, to: port) else {
                try? await app.reply(502, json: Self.error("The engine didn’t answer: \(error.localizedDescription)", type: "engine_unavailable"))
                return
            }
            first = engine
        }
        let current = Current(first)
        enum Side { case engineDone, appDone, appFailed }
        await withTaskGroup(of: Side.self) { group in
            group.addTask {
                if !(await self.relay(from: first, to: app, mending: mender())), again, let port = await self.host.engineAfterRestart(),
                   !Task.isCancelled, let engine = try? await self.connect(request, to: port) {
                    current.replace(with: engine)
                    _ = await self.relay(from: engine, to: app, mending: mender())
                }
                try? await app.write(nil, finish: true)
                return .engineDone
            }
            group.addTask {
                // Whatever else the app sends (the rest of a chunked body) goes to the engine answering it.
                do {
                    while true {
                        let (data, finished) = try await app.receiveSome()
                        if let data, !data.isEmpty { try await current.connection.write(data) }
                        if finished { return .appDone }
                    }
                } catch { return .appFailed }
            }
            // An app that has sent its request and closed its side still waits for the answer; one that went away
            // cancels it, which stops the engine generating for nobody.
            while let side = await group.next() {
                if side == .appDone { continue }
                break
            }
            group.cancelAll()
            current.cancel()
            app.cancel()
        }
    }

    /// Opens a connection to the engine on `port` and sends it the request.
    private func connect(_ request: HTTPRequest, to port: Int) async throws -> NWConnection {
        let engine = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(clamping: port))!, using: .tcp)
        do {
            try await engine.open(on: queue)
            try await engine.write(request.serialized(for: port))
            return engine
        } catch {
            engine.cancel()
            throw error
        }
    }

    /// Copies the engine's answer to the app as it comes, through `mender` when there is one, until the engine
    /// finishes or either side fails; true when any of it reached the app.
    private func relay(from engine: NWConnection, to app: NWConnection, mending mender: ToolCallMender? = nil) async -> Bool {
        var answered = false
        func send(_ data: Data) async -> Bool {
            guard !data.isEmpty else { return true }
            answered = true
            return (try? await app.write(data)) != nil
        }
        defer {
            if let report = mender?.report, report.calls > 0 { Task { @MainActor [host] in host.noteToolCalls(report) } }
        }
        while true {
            guard let (data, finished) = try? await engine.receiveSome() else {
                // Gone before answering: nothing held goes out, so the request can go to a restarted engine.
                if answered, let mender { _ = await send(mender.finish()) }
                return answered
            }
            if let data, !data.isEmpty {
                lock.withLock { sent &+= UInt64(data.count) }
                guard await send(mender?.feed(data) ?? data) else { return true }
            }
            if finished {
                if let mender { _ = await send(mender.finish()) }
                return answered
            }
        }
    }

    /// The engine connection a request is on, which a restart replaces.
    private final class Current: @unchecked Sendable {
        private let lock = NSLock()
        private var engine: NWConnection
        init(_ engine: NWConnection) { self.engine = engine }
        var connection: NWConnection { lock.withLock { engine } }
        func replace(with other: NWConnection) { lock.withLock { engine.cancel(); engine = other } }
        func cancel() { lock.withLock { engine.cancel() } }
    }

    /// An error both OpenAI and Anthropic clients read.
    static func error(_ message: String, type: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["type": "error", "error": ["message": message, "type": type, "code": type]])) ?? Data()
    }

    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var value: NWError?
        private var settled = false
        var error: NWError? { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ error: NWError?) { lock.lock(); if !settled { value = error; settled = true }; lock.unlock() }
    }
}

/// What the gateway asks of the app about the model it serves: ServerController, or a stand-in in the tests.
@MainActor protocol GatewayHost: AnyObject {
    /// The engine's own port while a model is loaded.
    var engineAddress: Int? { get }
    /// A model is being loaded for an app, or restarted.
    var switchingModel: Bool { get }
    /// The thinking level every request gets; nil leaves each app's own.
    var thinkingLevel: String? { get }
    /// Returns once no model is being loaded or restarted.
    func settled() async
    func authorized(_ key: String?) -> Bool
    /// The answer to GET /v1/models; nil leaves the request to the engine.
    func modelList(key: String?) async -> Data?
    func route(_ name: String, key: String?, local: Bool) -> ModelRoute
    /// Loads another model in place of the loaded one, and returns its API name.
    func load(onRequest model: LocalModel) async throws -> String
    /// The new engine's port once the restart under way finishes; nil when there is none, or it failed.
    func engineAfterRestart() async -> Int?
    /// Tool calls in answers are mended on the way to apps (Settings › Server).
    var repairsToolCalls: Bool { get }
    /// What one answer's tool calls needed.
    func noteToolCalls(_ report: ToolCallMender.Report)
}

extension ServerController: GatewayHost {}

/// An HTTP/1.1 request as an app sent it: its head, and its body when it states a length.
struct HTTPRequest {
    var method = ""
    var target = ""
    var version = "HTTP/1.1"
    var headers: [(name: String, value: String)] = []
    var body = Data()
    /// Its body comes in chunks, passed on as they arrive and never looked at.
    var chunked = false
    /// Its body was larger than its head allowed (`read`'s `limit`), so it wasn't read: the request gets an answer
    /// without it.
    var refused = false

    static let headLimit = 1 << 20
    /// Images and PDFs come inside the JSON; engines take up to 128 MB of it.
    static let bodyLimit = 512 << 20
    /// What a request that may not send more (no key, or an unpaired device) still can: enough for any refusal.
    static let unprovenLimit = 64 << 10

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The key the app sent: OpenAI's "Authorization: Bearer KEY", or Anthropic's "x-api-key: KEY".
    var apiKey: String? {
        if let value = header("x-api-key") { return value.trimmingCharacters(in: .whitespaces) }
        guard let value = header("Authorization"), value.lowercased().hasPrefix("bearer ") else { return nil }
        return String(value.dropFirst(7)).trimmingCharacters(in: .whitespaces)
    }

    /// The model a JSON body names.
    var modelName: String? {
        guard header("Content-Type")?.lowercased().contains("json") ?? true, body.first == UInt8(ascii: "{"),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return object["model"] as? String
    }

    /// Names another model in the body, leaving it as it was when it names that one already.
    mutating func rename(to id: String) {
        guard var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["model"] as? String != id else { return }
        object["model"] = id
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) { body = data }
    }

    /// Whether a Host header names this Mac's loopback, with any port: localhost or a name under .localhost, or a
    /// loopback address (127.0.0.0/8 in any form a browser or curl writes, ::1). A name that only starts like an
    /// address ("127.0.0.1.example.com") is somebody's site, which DNS can point anywhere.
    static func isLocal(host: String) -> Bool {
        var name = host.trimmingCharacters(in: .whitespaces).lowercased()
        if name.hasPrefix("[") {
            guard let close = name.firstIndex(of: "]") else { return false }
            name = String(name[name.index(after: name.startIndex)..<close])
        } else if let colon = name.lastIndex(of: ":") {
            name = String(name[..<colon])
        }
        if name.hasSuffix(".") { name.removeLast() }
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        // An address tied to an interface ("127.0.0.1%en0") is no name a browser sends.
        guard !name.isEmpty, !name.contains("%") else { return false }
        // Network's isLoopback covers 127.0.0.1 alone; the whole of 127.0.0.0/8 is this Mac's.
        if let address = IPv4Address(name) { return address.rawValue.first == 127 }
        if let address = IPv6Address(name) { return address.isLoopback || address.asIPv4?.rawValue.first == 127 }
        return false
    }

    /// The request for the engine on `port`: one request per connection, with the length of the body as it is now.
    /// The engine is asked as itself (Host 127.0.0.1): Nearloop has checked the name the app used.
    func serialized(for port: Int) -> Data {
        let dropped: Set<String> = chunked ? ["connection", "keep-alive", "proxy-connection", "expect", "host"]
                                           : ["connection", "keep-alive", "proxy-connection", "expect", "host", "content-length"]
        var lines = ["\(method) \(target) \(version)", "Host: 127.0.0.1:\(port)"]
        lines += headers.filter { !dropped.contains($0.name.lowercased()) }.map { "\($0.name): \($0.value)" }
        if !chunked { lines.append("Content-Length: \(body.count)") }
        lines.append("Connection: close")
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(body)
        return data
    }

    /// Reads one request; nil when the app closes first or sends something that isn't one. `limit` says, from the
    /// head, how large a body this request may send; a larger one isn't read (`refused`), so no one can make this Mac
    /// hold hundreds of megabytes without the key.
    static func read(from app: NWConnection, limit: (HTTPRequest) async -> Int = { _ in bodyLimit }) async throws -> HTTPRequest? {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        var end: Range<Data.Index>?
        while end == nil {
            let (data, finished) = try await app.receiveSome()
            if let data { buffer.append(data) }
            end = buffer.range(of: separator)
            if end == nil && (finished || buffer.count > headLimit) { return nil }
        }
        guard let end, let head = String(data: buffer[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard start.count == 3 else { return nil }
        var request = HTTPRequest(method: String(start[0]), target: String(start[1]), version: String(start[2]))
        request.headers = lines.compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]).trimmingCharacters(in: .whitespaces), String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
        }
        var body = Data(buffer[end.upperBound...])
        if request.header("Transfer-Encoding")?.lowercased().contains("chunked") == true {
            request.chunked = true
            request.body = body
            return request
        }
        let length = Int(request.header("Content-Length") ?? "0") ?? 0
        guard length >= 0, length <= bodyLimit else { return nil }
        // Judged by the length the head states, not by how much of the body came with it.
        if length > 0, length > (await limit(request)) {
            request.refused = true
            return request
        }
        // curl and others wait for this before sending a large body.
        if length > body.count, request.header("Expect")?.lowercased() == "100-continue" {
            try await app.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        while body.count < length {
            let (data, finished) = try await app.receiveSome()
            if let data { body.append(data) }
            if finished && body.count < length { return nil }
        }
        request.body = body.prefix(length)
        return request
    }
}

extension NWConnection {
    /// Whether the other end is on this Mac.
    var isLoopback: Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || address.asIPv4?.isLoopback == true
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }

    /// Connects, or throws when nothing answers.
    func open(on queue: DispatchQueue) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { state in
                switch state {
                case .ready: if once.first() { continuation.resume() }
                case .failed(let error), .waiting(let error): if once.first() { continuation.resume(throwing: error) }
                case .cancelled: if once.first() { continuation.resume(throwing: CancellationError()) }
                default: break
                }
            }
            start(queue: queue)
        }
        stateUpdateHandler = nil
    }

    func receiveSome() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 256 << 10) { data, _, finished, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: (data, finished)) }
            }
        }
    }

    func write(_ data: Data?, finish: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, isComplete: finish, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func reply(_ status: Int, json: Data, retryAfter: Int? = nil) async throws {
        let reason = [200: "OK", 403: "Forbidden", 502: "Bad Gateway", 503: "Service Unavailable"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\n"
        if let retryAfter { head += "Retry-After: \(retryAfter)\r\n" }
        var data = Data((head + "\r\n").utf8)
        data.append(json)
        try await write(data, finish: true)
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
}
