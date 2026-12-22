import AppKit
import Foundation
import SystemConfiguration

/// One completed request, from Kapitsa's per-request log summary (the rows of its Requests table).
struct RequestStat: Identifiable {
    let id: Int
    var time = Date()
    var client = ""
    let prompt: Int
    let cached: Int
    let prefillMs: Double?
    let output: Int
    let decodeMs: Double
    let tokensPerSecond: Double
    let finish: String
    let draftYield: Double?

    var promptSpeed: Double? {
        guard let prefillMs, prefillMs > 0 else { return nil }
        return Double(max(0, prompt - cached)) * 1000 / prefillMs
    }
    var cachePercent: Double { prompt > 0 ? Double(cached) / Double(prompt) * 100 : 0 }
}

/// A finished request as an engine's log line reports it (`EngineDriver.read`).
struct FinishedRequest {
    let prompt: Int
    let cached: Int
    let prefillMs: Double?
    let output: Int
    /// Time spent writing after the first token, and the tokens written in it.
    let decodeMs: Double
    let tokensPerSecond: Double
    let finish: String
    let draftYield: Double?
}

/// What the serving engine's log says: its settings, and the finished requests (the Requests table). The engine
/// reads its own lines (`EngineDriver.read`); this keeps the figures.
struct LogStats {
    /// The engine whose log this is.
    var engine = Engine.kapitsa
    var model = ""
    var context: Int?
    var decoding = ""
    var allocated = ""
    var budget = ""
    var drafter = ""
    /// The longest conversation that fits in the engine's memory budget, and what each token of it costs.
    var usableContext: Int?
    var kvPerTokenKB: Int?
    /// The SSD prompt cache: its size cap, conversations restored at load, and whether the disk is too full.
    var promptCacheLimit: String?
    var promptCacheRestored = 0
    var promptCacheNoRoom = false
    /// Whether the loaded model reads images, when the engine says; nil until then.
    var readsImages: Bool?
    /// Requests whose images the engine dropped, so far.
    var imagesRefused = 0
    /// The engine freed the model's memory after a while without requests; the next request reads it back.
    var weightsReleased = false
    var lastLine = ""

    init(engine: Engine = .kapitsa) { self.engine = engine }

    /// The context a conversation can actually use: the engine's fit, else the configured context.
    var effectiveContext: Int? { usableContext.map { min($0, context ?? $0) } ?? context }
    var requests: [RequestStat] = []
    /// Request IDs keep counting after old rows drop off the 50-row history.
    private var nextID = 1
    var outputTokens = 0
    var decodeTokens = 0
    var decodeMs = 0.0

    var meanSpeed: Double? { decodeMs > 0 ? Double(decodeTokens) * 1000 / decodeMs : nil }

    static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    static func groups(_ pattern: NSRegularExpression, _ line: String) -> [String]? {
        guard let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: line).map { String(line[$0]) } ?? ""
        }
    }

    /// Reads one log line; true when it was a finished request.
    @discardableResult
    mutating func consume(_ line: String) -> Bool {
        guard !line.isEmpty else { return false }
        lastLine = line
        guard let finished = engine.driver.read(line, into: &self) else { return false }
        let stat = RequestStat(id: nextID, prompt: finished.prompt, cached: finished.cached, prefillMs: finished.prefillMs,
                               output: finished.output, decodeMs: finished.decodeMs, tokensPerSecond: finished.tokensPerSecond,
                               finish: finished.finish, draftYield: finished.draftYield)
        nextID += 1
        requests.append(stat)
        if requests.count > 50 { requests.removeFirst() }
        outputTokens += stat.output
        // The decode interval starts after the first output token.
        if stat.decodeMs > 0 { decodeTokens += max(0, stat.output - 1); decodeMs += stat.decodeMs }
        return true
    }
}

/// Matches finished requests in the log, which don't name their client, to the client the dashboard showed
/// while each was in progress. Requests are paired by prompt size. Requests can finish in any order, so a
/// match uses up only its own observation; when two apps had requests of that size pending, nobody is credited.
struct ClientMatcher {
    private var seen: [(client: String, prompt: Int, at: Date)] = []
    /// Every client seen since the server started.
    private var everyone: Set<String> = []

    /// A request in progress, from a dashboard frame; each one is noted once and refreshed while on screen.
    mutating func saw(client: String, prompt: Int, at now: Date = Date()) {
        guard !client.isEmpty, client != "—" else { return }
        everyone.insert(client)
        if let index = seen.lastIndex(where: { $0.client == client && $0.prompt == prompt }) {
            seen[index].at = now
            return
        }
        seen.append((client, prompt, now))
        if seen.count > 64 { seen.removeFirst(seen.count - 64) }
    }

    /// The client of a finished request with this prompt size, or "" when it can't be told.
    mutating func client(forPrompt prompt: Int, at now: Date = Date()) -> String {
        // A request last on screen half an hour ago finished unlogged (cancelled, say) or was matched already.
        seen.removeAll { now.timeIntervalSince($0.at) > 1800 }
        // The exact size, else within 5%, since the dashboard shortens counts ("5.4K").
        var candidates = seen.indices.filter { seen[$0].prompt == prompt }
        if candidates.isEmpty { candidates = seen.indices.filter { abs(seen[$0].prompt - prompt) <= max(2, prompt / 20) } }
        guard !candidates.isEmpty else {
            // Never on screen: only when a single app has used this server is it safe to say which.
            return everyone.count == 1 ? everyone.first! : ""
        }
        let clients = Set(candidates.map { seen[$0].client })
        guard clients.count == 1, let client = clients.first else { return "" }
        let closest = candidates.min { abs(seen[$0].prompt - prompt) < abs(seen[$1].prompt - prompt) }!
        seen.remove(at: closest)
        return client
    }

    mutating func reset() { seen = []; everyone = [] }
}

/// What Kapitsa's terminal dashboard shows at this moment: the request in progress, if any.
struct LiveActivity: Equatable {
    enum State: Equatable { case idle, waiting, reading, writing }
    var state = State.idle
    var client = ""
    var prompt: Int?
    var cachedPercent: Int?
    var speed: Double?
    var tokens: Int?
    var elapsed: Double?
    var memory: String?
}

/// Reads Kapitsa's dashboard from the pseudo-terminal it draws on. Each redraw is wrapped in the terminal's
/// synchronized-update markers, so a complete frame is the text between them.
final class DashboardReader {
    private let queue = DispatchQueue(label: "kapitsa.dashboard")
    private var buffer = ""
    private var lastPublish = Date.distantPast
    private var last = LiveActivity()
    private var memory: String?
    private let publish: (LiveActivity) -> Void

    init(publish: @escaping (LiveActivity) -> Void) { self.publish = publish }

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }
    /// "pi  ·  5.4K prompt, 0% cached": Kapitsa shortens counts from 1,000 up (5.4K, 27K, 1.2M).
    private static let promptLine = regex(#"(\S.*?)\s+·\s+([\d.,]+)\s*([KkMm]?)\s+prompt,\s*(\d+)% cached"#)
    private static let writing = regex(#"writing ([\d.]+) tok/s"#)
    private static let reading = regex(#"reading ([\d.]+) tok/s"#)
    private static let progress = regex(#"([\d,]+) tokens\s+·\s+([\d.]+)s"#)
    private static let memory = regex(#"Memory\s+\S*\s*([\d.]+ of [\d.]+ GB)"#)

    private static func groups(_ pattern: NSRegularExpression, _ text: String) -> [String]? {
        guard let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }

    func feed(_ data: Data) {
        queue.async { [self] in
            buffer += String(decoding: data, as: UTF8.self)
            // The status card, with memory, is printed once as plain text outside the redraw frames.
            let outside = buffer.components(separatedBy: "\u{1B}[?2026h").first ?? ""
            if outside.contains("Memory"), let value = Self.parse(outside).memory, value != memory {
                memory = value
                last.memory = value
                publish(last)
            }
            guard let end = buffer.range(of: "\u{1B}[?2026l", options: .backwards) else {
                if buffer.count > 400_000 { buffer.removeFirst(buffer.count - 100_000) }
                return
            }
            let frames = buffer[..<end.lowerBound].components(separatedBy: "\u{1B}[?2026h")
            buffer = String(buffer[end.upperBound...])
            var activity = Self.parse(frames.last ?? "")
            activity.memory = activity.memory ?? memory
            // About four updates a second, plus every change of state.
            if activity.state != last.state || Date().timeIntervalSince(lastPublish) > 0.25 {
                last = activity
                lastPublish = Date()
                publish(activity)
            }
        }
    }

    /// "5.4K" → 5,400; "12,345" → 12,345; "1.2M" → 1,200,000. Shortened counts are within half a unit.
    static func count(_ number: String, unit: String) -> Int? {
        guard let value = Double(number.replacingOccurrences(of: ",", with: "")) else { return nil }
        let scale: Double = ["k": 1_000, "m": 1_000_000][unit.lowercased()] ?? 1
        return Int((value * scale).rounded())
    }

    static func parse(_ frame: String) -> LiveActivity {
        let text = frame.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[A-Za-z]|\x{1B}\][^\x{07}]*\x{07}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[\x{2800}-\x{28FF}│╭╮╰╯]"#, with: " ", options: .regularExpression)
        var live = LiveActivity()
        live.memory = groups(memory, text)?[0]
        if let g = groups(promptLine, text) {
            live.client = g[0].trimmingCharacters(in: .whitespaces)
            live.prompt = count(g[1], unit: g[2])
            live.cachedPercent = Int(g[3])
            live.state = .reading
        }
        if let g = groups(reading, text) { live.speed = Double(g[0]); live.state = .reading }
        if let g = groups(writing, text) { live.speed = Double(g[0]); live.state = .writing }
        if let g = groups(progress, text) {
            live.tokens = count(g[0], unit: "")
            live.elapsed = Double(g[1])
        }
        if live.state == .idle && text.contains("waiting for the engine") { live.state = .waiting }
        return live
    }
}

/// What this app needs to recognise its own server after a relaunch or crash.
struct ServerRecord: Codable {
    var pid: Int32
    var executable: String
    var modelPath: String
    var modelName: String
    var apiId: String
    var context: String
    var port: Int
    var log: String
    var offset: UInt64 = 0
    /// Where this run's lines begin in the log, which keeps earlier runs' lines above them.
    var logStart: UInt64?
    /// The key the server was started with; it stays in force until the next load.
    var apiKey: String?
    /// The profile the server was started with (Settings › Engine › Kapitsa Mode); a change there waits for the next load.
    var fast: Bool?
    /// The engine serving; nil in records from before Splash, which were all Kapitsa.
    var engine: Engine?
    /// The port the engine listens on, on this Mac only, behind Nearloop's own on `port` (Gateway); nil in records
    /// from before that, when apps reached the engine on `port` directly.
    var enginePort: Int?
    /// Whether Nearloop answers on the network as well as on this Mac (Settings › Server › Allow Network Access when
    /// the model loaded).
    var shared: Bool?
    /// The loop adapter's passes ("3 passes") when the model loaded with one (Home › Loop).
    var loop: String?
    /// All the model loaded with besides itself (a loop, a LoRA, lighter weights; `ServeSettings.variant`), which
    /// its memory is measured under; nil for none, and in records from before it, where `loop` stands for it.
    var variant: String?
    /// The LoRA adapter's name when a Splash model loaded with one.
    var lora: String?
    /// Whether Splash keeps its prompt cache across restarts, which it saves as it stops: it is given time to.
    var persistentCache: Bool?

    /// What the memory measured for this load is kept under.
    var measuredAs: String? { variant ?? loop }
}

/// What Nearloop does with a request naming a model (`ServerController.route`).
enum ModelRoute {
    /// Send it on as it is: the engine answers to that name.
    case forward
    /// Send it on naming the loaded model, which the engine answers to.
    case rename(String)
    /// Load this Library model first.
    case load(LocalModel)
}

@MainActor
final class ServerController: ObservableObject {
    static let shared = ServerController()

    enum Phase: Equatable { case stopped, starting, ready, stopping, failed(String), external }

    @Published private(set) var phase = Phase.stopped
    @Published private(set) var record: ServerRecord?
    @Published private(set) var stats = LogStats()
    /// How full each agent's conversation is on this run's model (Home's meters).
    @Published private(set) var contexts = ContextTracker()
    @Published private(set) var logLines: [String] = []
    @Published private(set) var processLabel = ""
    @Published private(set) var externalPort = 0
    /// What runs the server on externalPort that Nearloop didn't start: an app's name ("SomeApp"), else its program
    /// ("kapitsa" from a terminal); empty for iPhone Offload, which is Nearloop's own.
    @Published private(set) var externalHolder = ""
    /// The engine serving on externalPort, by what its server says of itself; nil when it isn't one Nearloop knows.
    @Published private(set) var externalEngine: Engine?
    @Published private(set) var memoryWarning: String?
    @Published private(set) var live = LiveActivity()
    private var swapAtStart = 0.0
    private var terminal: FileHandle?
    private var clients = ClientMatcher()
    /// An agent just launched by the app: its first sizeable request is recorded as its prompt size.
    private var measuring: (agent: String, since: Date)?

    func measurePrompt(of agent: String) { measuring = (agent, Date()) }

    private var process: Process?
    /// Nearloop's own listener on the server's port, in front of the engine.
    private var gateway: Gateway?
    /// A model being loaded because an app asked for it; requests wait for it.
    private var switching: Task<String, Error>?
    /// Keeps the gateway listening while one model is stopped for the next, or restarted.
    private var keepGateway = false
    /// A restart under way after the engine stopped unexpectedly (`restart(after:why:)`); requests wait for it.
    private var recovering: Task<Bool, Never>?
    private var recovery = RecoveryPolicy()
    private var freezeWatch = FreezeWatch()
    /// This run became ready at least once; a health check that fails later doesn't undo that.
    private var served = false
    /// Nearloop ended the engine because it stopped working (`FreezeWatch`): no crash of its own, but its end is
    /// recovered from as one.
    private var endedStuck = false
    /// The model this run was started with, for a restart.
    private var loadedModel: LocalModel?
    /// The model being started again after it stopped unexpectedly, for the pages to say so.
    @Published private(set) var restarting: String?
    /// The key of the run the gateway listens for, which still holds between two runs (a switch or a restart).
    private var gatewayKey: String?
    /// Holds off idle sleep while a model is loaded (Settings › Server › Keep This Mac Awake).
    private var awake: NSObjectProtocol?
    /// The context the loaded model was asked for, in tokens.
    private var requestedContext: Int?
    private var logOffset: UInt64 = 0
    private var monitor: Task<Void, Never>?
    private static var recordURL: URL { AppPaths.support.appendingPathComponent("server.json") }

    var owned: Bool { record != nil && [.starting, .ready, .stopping].contains(phase) }
    var running: Bool { owned || phase == .external }
    /// Whether a model can be loaded now: nothing of Nearloop's own is serving. A server another app runs doesn't
    /// stand in the way: the model is offered another port (choosePort).
    var canLoad: Bool { !owned && !Offload.shared.serving && recovering == nil }
    /// The port everything talks to: the loaded model's (which can differ from Settings › Server when another app
    /// held that), else the server found running (iPhone Offload's may be another one too), else the setting.
    var port: Int { record?.port ?? gateway?.port ?? (phase == .external && externalPort != 0 ? externalPort : Prefs.port) }
    /// The engine serving: the loaded model's, else the one found running; nil when nothing serves or it isn't an
    /// engine Nearloop knows.
    var engine: Engine? { record.map { $0.engine ?? .kapitsa } ?? (phase == .external ? externalEngine : nil) }

    init() {
        adoptExisting()
        monitor = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                await self?.refresh(tick: tick)
                tick += 1
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// The key clients must send: the one the running server started with, else the current setting.
    var apiKey: String { record?.apiKey ?? Prefs.apiKey }

    /// Starts the model's engine on `port`, or on the port in Settings › Server when none is given (choosePort picks
    /// one that is free when another app holds that). What to run comes from the engine (`EngineDriver.launch`).
    /// `remember` false (a benchmark) leaves the model and context chosen for the next load as they were.
    /// `previous`, for a restart, is the run it replaces: the new one keeps its key and network access.
    func start(_ model: LocalModel, context: String, port chosen: Int? = nil, remember: Bool = true,
               restarting previous: ServerRecord? = nil) throws {
        guard !owned else { throw Kapitsa.Failure(errorDescription: "A model is already running. Stop it before loading another.") }
        if recovering != nil, previous == nil {
            throw Kapitsa.Failure(errorDescription: "\(restarting ?? "The model") is being restarted. Wait for it, or stop it, before loading another.")
        }
        if Offload.shared.serving {
            throw Kapitsa.Failure(errorDescription: "iPhone Offload (Experimental) is serving \(Offload.shared.saved.modelName). Stop it there first.")
        }
        // A benchmark runs its own server; two models at once would defeat both memory checks and the measurement.
        guard BenchmarkRunner.shared.running == nil else {
            throw Kapitsa.Failure(errorDescription: "A benchmark is running. Wait for it to finish or cancel it before loading a model.")
        }
        let port = chosen ?? Prefs.port
        let network = previous.map { $0.shared ?? false } ?? Prefs.shareOnNetwork
        // Nearloop listens on the port itself (Gateway) and runs the engine on the next free one, on this Mac only.
        if gateway?.port != port || gateway?.network != network {
            stopGateway()
            let holder = Self.listener(port)
            if holder != 0 {
                throw Kapitsa.Failure(errorDescription: "Port \(port) is in use by \(Self.holder(holder)). Free the port or change it in Settings › Server.")
            }
        }
        guard let enginePort = Self.freePort(after: port, skipping: [ImageSidecar.port]) else {
            throw Kapitsa.Failure(errorDescription: "No free port was found after \(port) for \(model.engine.name). Choose another port in Settings › Server.")
        }
        let apiId = Self.apiId(for: model)
        var settings = ServeSettings(model: model, context: context, port: enginePort, apiId: apiId, memoryBudgetGB: try memoryBudget(for: model))
        if let previous {
            // Apps were set up with the key and address of the run that stopped; the restart keeps them.
            settings.apiKey = previous.apiKey ?? ""
            settings.shareOnNetwork = network
        }
        // Caches within their limits first: old models' prompt caches, long logs, old temporary files.
        Caches.maintain(keeping: model.path)
        let engine = model.engine
        let launch = try engine.driver.launch(model, settings)
        if gateway == nil { gateway = try Gateway(port: port, network: settings.shareOnNetwork, host: self) }

        let process = Process()
        process.terminationHandler = { [weak self] finished in
            Task { @MainActor in self?.processEnded(finished.terminationStatus) }
        }
        // Where this run's lines start in the log: an engine's own log keeps earlier runs above them, and so does
        // the log Nearloop keeps for an engine that only prints.
        let existing: UInt64
        var output: FileHandle?
        if launch.writesOwnLog {
            existing = ((try? FileManager.default.attributesOfItem(atPath: launch.log.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        } else {
            if !FileManager.default.fileExists(atPath: launch.log.path) { FileManager.default.createFile(atPath: launch.log.path, contents: nil) }
            guard let handle = FileHandle(forWritingAtPath: launch.log.path) else {
                throw Kapitsa.Failure(errorDescription: "Could not open \(engine.name)’s log at \(launch.log.path).")
            }
            existing = (try? handle.seekToEnd()) ?? 0
            output = handle
        }
        var terminal: FileHandle?, device: FileHandle?
        if launch.dashboard {
            // A pseudo-terminal, so the engine draws its live dashboard; the app reads the live figures from it.
            var master: Int32 = 0, slave: Int32 = 0
            var size = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
            guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw Kapitsa.Failure(errorDescription: "Could not open a terminal for \(engine.name).") }
            terminal = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            device = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
            let reader = DashboardReader { [weak self] activity in
                Task { @MainActor in self?.update(activity) }
            }
            terminal?.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil } else { reader.feed(data) }
            }
            var environment = launch.environment
            environment["TERM"] = "xterm-256color"
            environment["COLUMNS"] = "120"
            environment["LINES"] = "40"
            // /usr/bin/script gives the engine a terminal of its own as its controlling terminal (sized from this
            // one); without that, Kapitsa draws a one-line status instead of its full dashboard.
            process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            process.arguments = ["-q", "/dev/null", launch.executable.path] + launch.arguments
            process.environment = environment
            process.standardInput = device
            process.standardOutput = device
            process.standardError = device
        } else {
            process.executableURL = launch.executable
            process.arguments = launch.arguments
            process.environment = launch.environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output ?? FileHandle.nullDevice
            process.standardError = output ?? FileHandle.nullDevice
        }
        stats = LogStats(engine: engine)
        // An engine whose models record their vision part says no more about images than that.
        if engine.supports(.recordsVision) { stats.readsImages = model.vision }
        logLines = []
        logOffset = existing
        clients.reset()
        contexts.reset()
        live = LiveActivity()
        requestedContext = settings.contextTokens ?? model.contextTokens(context)
        do { try process.run() } catch {
            if record == nil, !keepGateway { stopGateway() }
            throw error
        }
        try? device?.close()
        try? output?.close()
        self.process = process
        self.terminal = terminal
        // Whether this Splash keeps its prompt cache across restarts: asked for, and a Splash that can (its arguments).
        let keepsCache = engine == .splash && launch.arguments.contains("--persistent-cache")
        record = ServerRecord(pid: process.processIdentifier, executable: launch.executable.path, modelPath: model.path,
                              modelName: model.name, apiId: apiId, context: context, port: port, log: launch.log.path,
                              logStart: existing, apiKey: settings.apiKey, fast: launch.fast, engine: engine,
                              enginePort: enginePort, shared: settings.shareOnNetwork,
                              loop: settings.loopAdapter.flatMap { LoopAdapter.read($0)?.label },
                              variant: settings.variant, lora: settings.lora.map { ($0 as NSString).lastPathComponent },
                              persistentCache: keepsCache)
        save()
        if keepsCache, let note = Splash.coldCacheNote(model, settings) { AppStore.shared.notice = note }
        if let note = launch.note { AppStore.shared.notice = note }
        gatewayKey = settings.apiKey
        phase = .starting
        served = false
        endedStuck = false
        freezeWatch.reset()
        loadedModel = model
        // Behind the terminal wrapper, signals and statistics go to the engine, its child.
        if launch.dashboard { trackEngine(of: process.processIdentifier) }
        memoryWarning = nil
        swapAtStart = SystemMemory.swapUsedGB()
        if remember {
            Prefs.choose(model)
            Prefs.remember(context: context, for: model)
        }
    }

    /// With Memory Protection on, the GPU memory the engine may use, after checking the model fits in it.
    private func memoryBudget(for model: LocalModel) throws -> Double? {
        guard Prefs.protectMemory else { return nil }
        let budget = SystemMemory.safeBudgetGB(), need = SystemMemory.estimatedNeedGB(model)
        if budget < 2 { throw Kapitsa.Failure(errorDescription: "Insufficient memory: less than 2 GB available. Close other apps and try again.") }
        if need > budget {
            throw Kapitsa.Failure(errorDescription: String(format: "Not enough free memory: %@ needs about %.0f GB and %.0f GB is free now, keeping %.0f GB for other apps. Close some apps, or turn off Memory Protection in Settings › Memory.", model.name, need, budget, Prefs.memoryMargin))
        }
        return budget
    }

    /// How long a stopping engine is given before it is forced: Splash saving its prompt cache to keep takes up to
    /// about 6 seconds, and a forced stop would lose it.
    static func stopGrace(_ record: ServerRecord) -> (signal: Int32, seconds: Double) {
        record.engine == .splash ? (SIGTERM, record.persistentCache == true ? 30 : 10) : (SIGINT, 5)
    }

    func stop() {
        // Between a crash and the restart there is no engine to stop, only the restart to call off.
        if record == nil, let recovering { recovering.cancel(); return }
        guard let record, owned else { return }
        phase = .stopping
        let pid = record.pid
        let grace = Self.stopGrace(record)
        if record.engine == .splash {
            // One stop signal, and time to finish: a second one, or a kill, would cut its cache's saving short.
            kill(pid, grace.signal)
            Task {
                for _ in 0..<Int(grace.seconds * 10) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    if kill(pid, 0) != 0 { return }
                }
                for child in Self.children(of: pid) { kill(child, SIGKILL) }
                kill(pid, SIGKILL)
            }
            return
        }
        kill(record.pid, SIGINT)
        Task {
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if kill(pid, 0) != 0 { return }
            }
            kill(pid, SIGTERM)
        }
    }

    /// Stops an owned server and waits briefly; used when the app quits.
    func stopAndWait() {
        guard let record, owned else { return }
        if record.engine == .splash {
            // Splash saves the prompt cache it keeps as it stops; quitting waits for that, a little longer than it
            // takes, before forcing it.
            let grace = record.persistentCache == true ? 15.0 : 6.0
            kill(record.pid, SIGTERM)
            for _ in 0..<Int(grace * 10) where kill(record.pid, 0) == 0 { usleep(100_000) }
            if kill(record.pid, 0) == 0 {
                for child in Self.children(of: record.pid) { kill(child, SIGKILL) }
                kill(record.pid, SIGKILL)
                usleep(200_000)
            }
        } else {
            kill(record.pid, SIGINT)
            for _ in 0..<60 where kill(record.pid, 0) == 0 { usleep(100_000) }
            if kill(record.pid, 0) == 0 { kill(record.pid, SIGTERM); usleep(300_000) }
        }
        // The main thread was blocked above, so the exit handler hasn't read the last requests: read them
        // now, or the next load starts after them and they never reach Usage.
        readLog(record.log)
        clear()
    }

    /// Signals and statistics go to the engine itself, the child of the terminal wrapper.
    private func trackEngine(of wrapper: Int32) {
        Task {
            for _ in 0..<40 {
                let output = await Task.detached { (try? Kapitsa.runSync("/usr/bin/pgrep", ["-P", String(wrapper)], timeout: 2))?.output ?? "" }.value
                if let child = output.split(separator: "\n").compactMap({ Int32($0) }).first {
                    if record?.pid == wrapper { record?.pid = child; save() }
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func update(_ activity: LiveActivity) {
        guard owned else { return }
        if let prompt = activity.prompt { clients.saw(client: activity.client, prompt: prompt) }
        live = activity
    }

    /// `known` false: the engine was running before this run of the app, so its exit status can't be had.
    private func processEnded(_ code: Int32, known: Bool = true) {
        let ended = record, stuck = endedStuck
        endedStuck = false
        process = nil
        terminal?.readabilityHandler = nil
        try? terminal?.close()
        terminal = nil
        live = LiveActivity()
        if let log = record?.log { readLog(log) }  // pick up the final lines before reporting
        let wasStopping = phase == .stopping, neverReady = !served
        let modelPath = record?.modelPath, driver = (record?.engine ?? .kapitsa).driver
        let verdict = ended == nil ? .leave
            : recovery.verdict(code: known ? code : nil, asked: wasStopping, served: served, froze: stuck,
                               enabled: Prefs.restartEngine, benchmarking: BenchmarkRunner.shared.running != nil)
        // A restart keeps Nearloop listening on the port, so apps' requests wait for it instead of failing.
        if verdict == .restart { keepGateway = true }
        clear()
        if verdict == .restart, let ended {
            restart(after: ended, why: stuck ? "stopped responding" : "stopped unexpectedly (code \(code))")
            return
        }
        // The terminal wrapper may exit cleanly even when the engine fails, so a server that never became ready failed.
        if wasStopping || (!neverReady && !stuck && RecoveryPolicy.deliberate.contains(code)) {
            phase = .stopped
        } else {
            let hint = driver.failure(in: logLines) ?? ""
            var reason = stuck ? "\(ended?.modelName ?? driver.name) stopped responding, so Nearloop ended it."
                : hint.isEmpty ? "\(driver.name) exited with code \(code)." : hint
            if verdict == .giveUp {
                reason = "\(ended?.modelName ?? driver.name) stopped unexpectedly \(RecoveryPolicy.limit) times in \(Int(RecoveryPolicy.window / 60)) minutes, so Nearloop left it stopped. " + reason
            }
            phase = .failed(reason)
            // The engine refused the model itself while loading: the Library shows it as Unsupported from now on.
            if neverReady, let modelPath, driver.rememberRefusal(of: modelPath, from: logLines) {
                Task { await AppStore.shared.scan() }
            }
        }
    }

    private func clear() {
        record = nil
        try? FileManager.default.removeItem(at: Self.recordURL)
        if !keepGateway { stopGateway() }
        updateAwake()
    }

    private func stopGateway() {
        gateway?.stop()
        gateway = nil
        gatewayKey = nil
    }

    // MARK: - Restarting an engine that stopped

    /// Starts the model of a run that ended unexpectedly again, on the same port with the same key, while Nearloop
    /// keeps listening there: requests wait for it (`settled`) and go to the new engine. The memory check applies as
    /// for any load, so a Mac that is short of memory now leaves the model stopped instead.
    private func restart(after ended: ServerRecord, why: String) {
        recovery.noteRestart()
        restarting = ended.modelName
        phase = .starting
        let model = loadedModel?.path == ended.modelPath ? loadedModel : AppStore.shared.model(at: ended.modelPath)
        recovering = Task { [weak self] () -> Bool in
            guard let self else { return false }
            defer {
                self.keepGateway = false
                self.recovering = nil
                self.restarting = nil
            }
            do {
                guard let model, let port = self.gateway?.port else {
                    throw Kapitsa.Failure(errorDescription: "\(ended.modelName) is no longer in the Library.")
                }
                // A moment for macOS to take back what the engine held.
                try await Task.sleep(nanoseconds: 1_000_000_000)
                await model.engine.driver.prepare()
                try self.start(model, context: ended.context, port: port, remember: false, restarting: ended)
                try await self.waitUntilReady(model.name)
                AppStore.shared.notice = "\(ended.modelName) \(why), so Nearloop restarted it. Apps using it carry on."
                return true
            } catch {
                guard self.record == nil else { return false }
                self.stopGateway()
                // Called off with Stop, while waiting or loading: nothing failed.
                if error is CancellationError || self.phase == .stopped {
                    self.phase = .stopped
                } else {
                    self.phase = .failed("\(ended.modelName) \(why), and Nearloop couldn’t restart it: \(error.localizedDescription)")
                }
                return false
            }
        }
    }

    /// Takes one sample for the freeze watch; ends an engine that is stuck, whose end then restarts it
    /// (`processEnded`). True when it was ended.
    private func watchForFreeze(healthy: Bool, of run: ServerRecord) -> Bool {
        guard Prefs.restartEngine, BenchmarkRunner.shared.running == nil else { freezeWatch.reset(); return false }
        // Behind the terminal wrapper, until the engine under it is found, the pair is watched together.
        let pids = [run.pid] + Self.children(of: run.pid)
        let cpu = pids.compactMap(FreezeWatch.cpuSeconds(of:))
        let size = (try? FileManager.default.attributesOfItem(atPath: run.log)[.size] as? NSNumber)?.uint64Value
        let sample = FreezeWatch.Sample(healthy: healthy, cpuSeconds: cpu.isEmpty ? nil : cpu.reduce(0, +), logSize: size,
                                        sentBytes: gateway?.sentBytes ?? 0, busy: (gateway?.activeRequests ?? 0) > 0, now: Date())
        guard freezeWatch.stuck(after: sample), record?.pid == run.pid else { return false }
        endedStuck = true
        for pid in Self.children(of: run.pid) { kill(pid, SIGKILL) }
        kill(run.pid, SIGKILL)
        return true
    }

    /// A process's children.
    nonisolated static func children(of pid: Int32) -> [Int32] {
        var buffer = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(pid, &buffer, Int32(buffer.count * MemoryLayout<pid_t>.size))
        return count > 0 ? Array(buffer.prefix(Int(count))).filter { $0 > 0 } : []
    }

    /// For a request whose engine went away before answering: waits for the restart Nearloop makes in its place, and
    /// returns the new engine's port; nil when the engine isn't being restarted, or the restart failed.
    func engineAfterRestart() async -> Int? {
        // The engine's end reaches Nearloop a moment after its connections close.
        for _ in 0..<30 where recovering == nil {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let recovering, await recovering.value, phase == .ready else { return nil }
        return engineAddress
    }

    var repairsToolCalls: Bool { Prefs.repairToolCalls }

    /// Counts one answer's tool calls, and what they needed, for the loaded model in Usage.
    func noteToolCalls(_ report: ToolCallMender.Report) {
        guard let model = record?.modelName, !model.isEmpty else { return }
        UsageStore.shared.record(toolCalls: report, model: model)
        SessionStore.shared.update { $0.note(toolCalls: ToolCallTally(report), agent: report.agent) }
    }

    private func save() {
        guard var record else { return }
        record.offset = logOffset
        if let data = try? JSONEncoder().encode(record) { try? data.write(to: Self.recordURL, options: .atomic) }
    }

    /// Re-attach to a server this app started before it was quit or crashed.
    private func adoptExisting() {
        guard let data = try? Data(contentsOf: Self.recordURL),
              let saved = try? JSONDecoder().decode(ServerRecord.self, from: data) else { return }
        let expected = URL(fileURLWithPath: saved.executable).resolvingSymlinksInPath().path
        guard kill(saved.pid, 0) == 0, Self.executable(of: saved.pid) == expected else { clear(); return }
        record = saved
        // Nearloop's listener went with the app that quit; apps reach the engine through it again.
        if saved.enginePort != nil {
            gateway = try? Gateway(port: saved.port, network: saved.shared ?? false, host: self)
            gatewayKey = saved.apiKey
        }
        // Lines before this were already counted; reading them again would record their usage twice.
        logOffset = saved.offset
        // A record from before logStart was saved: this run's settings are near the end of what was read.
        replaySettings(saved.log, from: saved.logStart ?? (saved.offset > 8_000_000 ? saved.offset - 8_000_000 : 0), to: saved.offset)
        phase = .starting
    }

    private func refresh(tick: Int) async {
        // Each wait below leaves time for a load, a stop or a switch: what was asked before it is then about a state
        // that is gone, and must not be set over the new one.
        if let record {
            // (By its log, since the pid changes once the engine behind the terminal wrapper is found.)
            func current() -> Bool { self.record?.log == record.log && self.record?.logStart == record.logStart }
            readLog(record.log)
            if kill(record.pid, 0) != 0 && process == nil {
                // An adopted server has no termination handler, nor an exit status to read.
                processEnded(0, known: false)
                return
            }
            let driver = (record.engine ?? .kapitsa).driver
            let enginePort = record.enginePort ?? record.port
            updateAwake()
            if phase == .starting, await Self.healthy(enginePort, readiness: driver.readiness), phase == .starting, current() {
                phase = .ready
                served = true
                if record.engine == .splash {
                    // Which of Splash's prompt cache folders is this model's, so it isn't trimmed as it loads next time.
                    let model = record.modelPath, root = Caches.Folders.current.splashCache
                    Task.detached(priority: .utility) {
                        if let folder = Caches.heldFolder(in: root) { Prefs.rememberSplashCache(folder, for: model) }
                    }
                }
                // An engine that doesn't log its context and memory says them once it's ready. The context asked
                // for stays as the context; what memory lets a conversation have is the usable one.
                let status = await driver.servedStatus(port: enginePort, apiKey: apiKey, logStart: record.logStart)
                guard current() else { return }
                if let usable = status.usableContext {
                    if stats.context == nil { stats.context = requestedContext ?? usable }
                    stats.usableContext = usable
                }
                if let allocated = status.allocated { stats.allocated = allocated }
                // What the engine really holds for this model replaces the estimate for it from now on.
                if let bytes = status.allocatedBytes, bytes > 0 {
                    if let model = AppStore.shared.model(at: record.modelPath) {
                        SystemMemory.rememberAllocated(bytes, resident: status.residentTokens, for: model, loop: record.measuredAs)
                    } else {
                        SystemMemory.remember(bytes, resident: status.residentTokens,
                                              key: SystemMemory.measureKey(record.modelPath, loop: record.measuredAs))
                    }
                }
            }
            if served, [.ready, .starting].contains(phase), tick % 6 == 0 {
                // A run that served and has stopped answering shows as loading, and is watched for being stuck.
                var healthy = false
                if phase == .ready { healthy = await Self.healthy(enginePort, readiness: driver.readiness) }
                guard current(), phase != .stopping else { return }
                if phase == .ready, !healthy { phase = .starting }
                if watchForFreeze(healthy: healthy, of: record) { return }
            }
            if tick % 4 == 0 {
                let name = driver.name
                let label = await Task.detached { Self.usage(record.pid, name: name) }.value
                let (level, swap) = await Task.detached { (SystemMemory.pressure(), SystemMemory.swapUsedGB()) }.value
                guard current() else { return }
                processLabel = label
                memoryWarning = level >= 4 ? "Critical memory pressure. Close other apps or load a smaller model."
                    : swap - swapAtStart > 1 ? String(format: "Swap increased by %.1f GB since load. Performance may degrade.", swap - swapAtStart)
                    : level >= 2 ? "Elevated memory pressure." : nil
            }
        } else if tick % 6 == 0, gateway == nil {
            // (While a model is switched or restarted, the listener on the port is Nearloop's own.)
            // iPhone Offload serves on the port it was started on, which is another one when an app held this one.
            let offload = Offload.shared
            let port = offload.serving ? offload.saved.port : Prefs.port
            func idle() -> Bool { self.record == nil && gateway == nil }
            let pid = await Task.detached { Self.listener(port) }.value
            guard idle() else { return }
            if pid != 0 {
                let holder = offload.owns(port: port) ? "" : await Task.detached { Self.holder(pid) }.value
                // iPhone Offload's server answers as Kapitsa's, so Kapitsa connects agents to it as to its own.
                let engine = await Engines.serving(port: port, apiKey: Prefs.apiKey)
                guard idle() else { return }
                externalPort = port
                externalHolder = holder
                externalEngine = engine
                if case .failed = phase {} else { phase = .external }
                let label = await Task.detached { Self.usage(pid) }.value
                if idle() { processLabel = label }
            } else if phase == .external {
                phase = .stopped
                externalEngine = nil
            }
        }
    }

    /// Reads what the engine logged since the last look, now rather than at the next half-second tick: Chat asks
    /// right after a reply whether its images went in.
    func refreshLog() {
        if let log = record?.log { readLog(log) }
    }

    private func readLog(_ path: String) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < logOffset { logOffset = 0; stats = LogStats(engine: record?.engine ?? .kapitsa); logLines = [] }
        guard size > logOffset else { return }
        try? handle.seek(toOffset: logOffset)
        let data = handle.readData(ofLength: Int(min(size - logOffset, 2_000_000)))
        guard let end = data.lastIndex(of: 10) else { return }  // wait for a whole line
        logOffset += UInt64(end + 1)
        let lines = String(decoding: data[...end], as: UTF8.self).split(separator: "\n").map(String.init)
        for line in lines {
            if stats.consume(line), var last = stats.requests.popLast() {
                let client = clients.client(forPrompt: last.prompt)
                last.client = client.isEmpty ? "—" : client
                stats.requests.append(last)
                let model = record?.modelName ?? stats.model
                UsageStore.shared.record(prompt: last.prompt, cached: last.cached, output: last.output,
                                         model: model, client: last.client)
                let compacted = contexts.sessions[client]?.compaction
                contexts.note(client: client, prompt: last.prompt, output: last.output)
                let request = last
                SessionStore.shared.update { log in
                    log.note(request, client: client, model: model)
                    if let now = contexts.sessions[client]?.compaction, now != compacted { log.noteCompaction(client: client, model: model) }
                }
                measure(last)
            } else if let prompt = ContextTracker.refusal(in: line) {
                let client = clients.client(forPrompt: prompt)
                contexts.refused(prompt: prompt, client: client.isEmpty ? nil : client)
                let model = record?.modelName ?? stats.model
                SessionStore.shared.update { $0.noteRefusal(client: client, model: model) }
            }
        }
        // Kapitsa's own per-token figure replaces the config-based estimate for this model from now on.
        if let kilobytes = stats.kvPerTokenKB, let path = record?.modelPath, Prefs.kvMeasured[path] != kilobytes * 1024 {
            var measured = Prefs.kvMeasured
            measured[path] = kilobytes * 1024
            Prefs.kvMeasured = measured
        }
        save()
        logLines.append(contentsOf: lines)
        if logLines.count > 800 { logLines.removeFirst(logLines.count - 800) }
    }

    /// Records the launched agent's first sizeable request as its prompt size. Only a request the dashboard
    /// showed as that agent's counts, so another app's conversation finishing meanwhile isn't taken for it.
    private func measure(_ request: RequestStat) {
        guard let (agent, since) = measuring else { return }
        guard Date().timeIntervalSince(since) < 900 else { measuring = nil; return }
        // A title or summary request is small; the agent's real first turn carries its whole prompt.
        // Kapitsa names clients from their User-Agent ("claude", "opencode", "pi", "codex…").
        guard request.prompt >= 2_000, request.client.lowercased().hasPrefix(Agents.clientName(agent).lowercased()) else { return }
        var seen = Prefs.agentPrompts
        seen[agent] = request.prompt
        Prefs.agentPrompts = seen
        measuring = nil
    }

    /// After re-attaching, the lines of this run before the saved offset were counted already, but the
    /// engine's settings (context, memory budget, drafter, prompt cache) are in them too. Read them again
    /// for those and for the request history, without recording any usage twice.
    private func replaySettings(_ path: String, from start: UInt64, to end: UInt64) {
        guard end > start, let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: start)
        // The settings come first in a run; a long run's later requests aren't needed for them.
        let data = handle.readData(ofLength: Int(min(end - start, 8_000_000)))
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        var replayed = LogStats(engine: record?.engine ?? .kapitsa)
        for line in lines {
            if replayed.consume(line), var last = replayed.requests.popLast() {
                last.client = "—"
                replayed.requests.append(last)
            }
        }
        stats = replayed
        logLines = Array(lines.suffix(800))
    }

    // MARK: - System queries

    /// Whether the server answers ready: by default Kapitsa's /health, else the address the engine names
    /// (`EngineDriver.readiness`).
    nonisolated static func healthy(_ port: Int, readiness: (path: String, status: String) = ("health", "ok")) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(readiness.path)") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["status"] as? String == readiness.status
    }

    nonisolated static func listener(_ port: Int) -> Int32 {
        let output = (try? Kapitsa.runSync("/usr/sbin/lsof", ["-nP", "-t", "-iTCP:\(port)", "-sTCP:LISTEN"], timeout: 3))?.output ?? ""
        return output.split(separator: "\n").compactMap { Int32($0) }.first ?? 0
    }

    nonisolated static func executable(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }

    /// Who runs the process on a port, as a person would name it: the app whose bundle holds the program
    /// ("SomeApp" for …/SomeApp.app/Contents/…/python3), else the program itself ("kapitsa").
    nonisolated static func holder(_ pid: Int32) -> String {
        let path = executable(of: pid)
        if let bundle = path.range(of: ".app/") { return URL(fileURLWithPath: String(path[..<bundle.lowerBound])).lastPathComponent }
        return path.isEmpty ? "another app" : URL(fileURLWithPath: path).lastPathComponent
    }

    /// Whether a server could listen on the port: binding it works on the loopback and on every address (with
    /// SO_REUSEADDR, as Kapitsa binds, so connections closed a moment ago don't count; this also finds another
    /// user's server, which lsof can't see), and nothing listens there.
    nonisolated static func portFree(_ port: Int) -> Bool {
        guard (1024...65535).contains(port) else { return false }
        for address: UInt32 in [0x7f00_0001, 0] {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var socketAddress = sockaddr_in()
            socketAddress.sin_family = sa_family_t(AF_INET)
            socketAddress.sin_port = in_port_t(UInt16(port).bigEndian)
            socketAddress.sin_addr = in_addr(s_addr: address.bigEndian)
            let bound = withUnsafePointer(to: &socketAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if bound != 0 { return false }
        }
        return listener(port) == 0
    }

    /// The first free port after `port`, up to 100 further.
    nonisolated static func freePort(after port: Int, skipping: Set<Int> = []) -> Int? {
        guard port < 65535 else { return nil }
        return ((port + 1)...min(port + 100, 65535)).first { !skipping.contains($0) && portFree($0) }
    }

    /// The port for a model Nearloop is about to serve: `wanted` when given and free (a reload keeps its port), else
    /// the one in Settings › Server when it's free. When another app holds that, the person is offered the next free
    /// port, for this time or from now on (Chat, agents and the addresses on Home follow the port the model runs
    /// on). nil when they cancel.
    func choosePort(for what: String, wanted: Int? = nil) async throws -> Int? {
        if let wanted {
            if gateway?.port == wanted { return wanted }
            if await Task.detached(operation: { Self.portFree(wanted) }).value { return wanted }
        }
        let configured = Prefs.port
        if await Task.detached(operation: { Self.portFree(configured) }).value { return configured }
        if Offload.shared.owns(port: configured) {
            throw Kapitsa.Failure(errorDescription: "iPhone Offload (Experimental) is serving \(Offload.shared.saved.modelName) on port \(configured). Stop it there first.")
        }
        let skipping: Set<Int> = [ImageSidecar.port]
        let (holder, free) = await Task.detached { () -> (String, Int?) in
            let pid = Self.listener(configured)
            return (pid == 0 ? "another app" : Self.holder(pid), Self.freePort(after: configured, skipping: skipping))
        }.value
        guard let free else {
            throw Kapitsa.Failure(errorDescription: "Port \(configured) is in use by \(holder), and no free port was found after it. Choose another port in Settings › Server.")
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Port \(configured) is in use by \(holder)"
        alert.informativeText = "\(what) can run on port \(free) instead. Chat, coding agents started from Nearloop and the addresses under Connect Other Apps use the port the model runs on. Apps you set up yourself with port \(configured) need the new address."
        alert.addButton(withTitle: "Use Port \(free)")
        alert.addButton(withTitle: "Always Use Port \(free)")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return free
        case .alertSecondButtonReturn:
            UserDefaults.standard.set(free, forKey: "port")  // (Settings › Server shows it)
            return free
        default:
            return nil
        }
    }

    nonisolated static func usage(_ pid: Int32, name shown: String? = nil) -> String {
        let output = (try? Kapitsa.runSync("/bin/ps", ["-p", String(pid), "-o", "%cpu=,rss=,comm="], timeout: 2))?.output ?? ""
        let parts = output.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let rss = Double(parts[1]) else { return "" }
        let name = shown ?? URL(fileURLWithPath: String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent
        return "\(name) · PID \(pid) · CPU \(parts[0])% · RAM \(String(format: "%.1f", rss / 1_048_576)) GiB"
    }

    /// Ask the running model for a short reply; records it as tested when it answers.
    func verify(_ model: LocalModel) async throws -> String {
        guard let record, phase == .ready else { throw Kapitsa.Failure(errorDescription: "The model is still loading.") }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(record.enginePort ?? record.port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": record.apiId, "max_tokens": 48, "temperature": 0,
            "messages": [["role": "user", "content": "Reply with exactly the word OK."]],
            "chat_template_kwargs": ["enable_thinking": false],
        ])
        let started = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Kapitsa.Failure(errorDescription: "Verification request failed.")
        }
        let message = ((object["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]) ?? [:]
        let text = ((message["content"] as? String) ?? (message["reasoning_content"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = ((object["usage"] as? [String: Any])?["completion_tokens"] as? Int) ?? 0
        guard tokens > 0 || !text.isEmpty else { throw Kapitsa.Failure(errorDescription: "Verification failed: the model returned no output.") }
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        Registry.record(model.path, RegistryEntry(note: "Verified on this Mac",
                                                  date: day, context: record.context, reply: String(text.prefix(80))))
        return String(format: "%.2f s", Date().timeIntervalSince(started))
    }
}

// MARK: - Serving several models through one address

extension ServerController {
    /// The name the API gives a Library model: its name with what isn't a letter, digit, "_", "." or "-" as "-", and
    /// the start of its identity, so two models of one name differ.
    nonisolated static func apiId(for model: LocalModel) -> String {
        model.name.replacingOccurrences(of: #"[^A-Za-z0-9_.-]+"#, with: "-", options: .regularExpression) + "-" + model.id.prefix(6)
    }

    /// The engine's own port while it serves; nil when no model is loaded.
    var engineAddress: Int? { record.map { $0.enginePort ?? $0.port } }

    /// This Mac's name on the local network ("Someones-MacBook-Pro.local"), as Bonjour announces it.
    nonisolated static var networkHost: String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return nil }
        return name + ".local"
    }

    /// The address apps on other computers use: set when the loaded model is shared on the network.
    var networkURL: String? {
        guard let record, record.shared == true, let host = Self.networkHost else { return nil }
        return "http://\(host):\(record.port)"
    }

    /// The thinking level Home sets for the loaded model, which every request gets; nil leaves each app's own.
    var thinkingLevel: String? {
        guard let record, let model = AppStore.shared.model(at: record.modelPath) else { return nil }
        return Thinking.level(for: model)
    }

    /// A model is being loaded for an app (`load(onRequest:)`), or restarted after it stopped unexpectedly.
    var switchingModel: Bool { switching != nil || recovering != nil }

    /// Returns once no model is being loaded for an app or restarted.
    func settled() async {
        while true {
            if let switching { _ = try? await switching.value; continue }
            if let recovering { _ = await recovering.value; continue }
            return
        }
    }

    /// The key an app sent is the server's, or the server needs none. Between two runs (a switch or a restart) the
    /// gateway's own key holds.
    func authorized(_ key: String?) -> Bool {
        let expected = record?.apiKey ?? gatewayKey ?? ""
        return expected.isEmpty || key == expected
    }

    /// The models an app can ask for, for GET /v1/models: the loaded one as its engine describes it, then the same
    /// under the name that always means the loaded model, then every other model in the Library that loads.
    /// nil leaves the request to the engine: no model is ready, or the key is wrong (the engine says so).
    func modelList(key: String?) async -> Data? {
        guard let record, phase == .ready, authorized(key),
              let url = URL(string: "http://127.0.0.1:\(record.enginePort ?? record.port)/v1/models") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        if let apiKey = record.apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let listed = object["data"] as? [[String: Any]], !listed.isEmpty else { return nil }
        // The engine may list models it could fetch besides the one it serves; only the served one is kept.
        let served = listed.first { $0["id"] as? String == record.apiId } ?? listed[0]
        var alias = served
        alias["id"] = ServeSettings.anyModel
        var entries = [served, alias]
        if Prefs.loadOnRequest {
            entries += AppStore.shared.runnable.filter { $0.path != record.modelPath }.map { model in
                ["id": Self.apiId(for: model), "object": "model", "created": 0, "owned_by": model.engine.driver.owner,
                 "name": model.name] as [String: Any]
            }
        }
        object["data"] = entries
        return try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    /// What to do with a request naming `name`. The loaded model's names go on as they are; another Library model's
    /// loads it, when Settings › Server allows that and the app may (on this Mac, or with the API key from another
    /// computer, as a model can't be changed by anyone on the network without one); any other name means the
    /// loaded model, so an app set up for one keeps working with the next.
    func route(_ name: String, key: String?, local: Bool) -> ModelRoute {
        guard let record else { return .forward }
        return Self.route(name, for: record, authorized: authorized(key), local: local,
                          library: Prefs.loadOnRequest ? AppStore.shared.runnable : [])
    }

    /// `route`'s decision from what it rests on: the loaded run, whether the app sent the key (or none is needed),
    /// whether it is on this Mac, and the Library models a request may load (none with loading on request off).
    nonisolated static func route(_ name: String, for record: ServerRecord, authorized: Bool, local: Bool,
                                  library: [LocalModel]) -> ModelRoute {
        let engine = record.engine ?? .kapitsa
        if name.isEmpty || name == record.apiId || name == ServeSettings.anyModel { return .forward }
        if authorized, local || !(record.apiKey ?? "").isEmpty,
           let model = library.first(where: { apiId(for: $0) == name })
            ?? library.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),
           model.path != record.modelPath {
            return .load(model)
        }
        // Kapitsa answers to any name; Splash only to the ones it was started with.
        return engine == .kapitsa ? .forward : .rename(record.apiId)
    }

    /// Loads the Library model an app asked for in place of the loaded one, once the requests in progress finish,
    /// and returns its API name. Requests that arrive meanwhile wait for it (`settled`).
    func load(onRequest model: LocalModel) async throws -> String {
        await settled()
        if let record, record.modelPath == model.path { return record.apiId }
        // A benchmark's model stays until the benchmark ends, so its figures are all of one model.
        if let benchmarked = BenchmarkRunner.shared.running {
            throw Kapitsa.Failure(errorDescription: "\(benchmarked.name) is being benchmarked on this Mac, so \(model.name) can’t be loaded until that finishes.")
        }
        let task = Task { () throws -> String in
            defer { switching = nil }
            return try await switchModel(to: model)
        }
        switching = task
        return try await task.value
    }

    private func switchModel(to model: LocalModel) async throws -> String {
        guard let gateway, let old = record, phase == .ready else {
            throw Kapitsa.Failure(errorDescription: "Nearloop can’t load \(model.name) now: no model is ready to be replaced.")
        }
        guard await gateway.waitUntilIdle(seconds: 120) else {
            throw Kapitsa.Failure(errorDescription: "\(old.modelName) is still answering another request, so \(model.name) wasn’t loaded. Try again when it finishes.")
        }
        AppStore.shared.notice = "An app asked for \(model.name): loading it in place of \(old.modelName)…"
        let previous = AppStore.shared.model(at: old.modelPath)
        keepGateway = true
        defer { keepGateway = false }
        let grace = Self.stopGrace(old).seconds
        stop()
        // stop() asks the engine to quit, and forces it after its grace (Splash saving its cache takes longer).
        for _ in 0..<Int((grace + 10) * 10) where record != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard record == nil else { throw Kapitsa.Failure(errorDescription: "\(old.modelName) didn’t stop, so \(model.name) wasn’t loaded.") }
        do {
            await model.engine.driver.prepare()
            try start(model, context: Prefs.context(for: model), port: gateway.port)
            try await waitUntilReady(model.name)
            return record?.apiId ?? Self.apiId(for: model)
        } catch {
            // The model that was loaded comes back, so the apps using it keep working.
            if record == nil, let previous {
                try? start(previous, context: old.context, port: gateway.port)
            }
            if record == nil { stopGateway() }
            AppStore.shared.errorMessage = "An app asked for \(model.name), which didn’t load: \(error.localizedDescription)"
            throw error
        }
    }

    func waitUntilReady(_ name: String) async throws {
        while true {
            switch phase {
            case .ready: return
            case .failed(let reason): throw Kapitsa.Failure(errorDescription: reason)
            case .stopped, .external: throw Kapitsa.Failure(errorDescription: "\(name) stopped while loading.")
            case .starting, .stopping: try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// Holds off idle sleep while a model is loaded, when Settings › Server says to, so apps on other computers can
    /// reach it; the display still sleeps.
    func updateAwake() {
        let wanted = record != nil && Prefs.keepAwake
        if wanted, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Nearloop is serving a model")
        } else if !wanted, let activity = awake {
            ProcessInfo.processInfo.endActivity(activity)
            awake = nil
        }
    }
}
