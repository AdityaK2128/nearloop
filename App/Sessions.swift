import Foundation

/// One app's or agent's working session on one model: its requests, one after another, until it is quiet for
/// half an hour (as the context meter counts a conversation) or another model is loaded. Usage › Sessions lists
/// them, so one agent run can be judged on its own: how much it sent, how much the prompt cache saved, how its
/// tool calls went and which step took longest.
struct AgentSession: Codable, Identifiable, Equatable {
    /// The slowest request: the engine's time on it, and how much of that went to reading the prompt.
    struct Step: Codable, Equatable {
        let seconds: Double
        let reading: Double
        let prompt: Int
        let cached: Int
        let output: Int
        let at: Date
    }

    var id = UUID()
    /// The app or agent as the engine named it; "" when it couldn't be told.
    let client: String
    let model: String
    let started: Date
    var ended: Date
    var requests = 0
    var prompt = 0
    var cached = 0
    var output = 0
    /// The engine's time on the session's requests, reading and writing.
    var busy: Double = 0
    var toolCalls = ToolCallTally()
    var compactions = 0
    var refusals = 0
    var slowest: Step?

    var cacheShare: Double { prompt > 0 ? Double(cached) / Double(prompt) : 0 }
}

/// The sessions, from finished requests, tool-call reports and the context meter's notes. Pure, for testing;
/// `SessionStore` keeps it and saves it.
struct SessionLog: Equatable {
    private(set) var sessions: [AgentSession] = []
    /// Tool-call reports that came before their session's first request, by the agent they came from.
    private var pending: [(agent: String, tally: ToolCallTally, at: Date)] = []

    /// Kept: the newest this many, none older than `keepDays`.
    static let limit = 200
    static let keepDays = 90
    /// A tool-call report goes to a session active this recently.
    static let reportWindow: TimeInterval = 120

    init(_ sessions: [AgentSession] = []) { self.sessions = sessions }

    static func == (a: SessionLog, b: SessionLog) -> Bool { a.sessions == b.sessions && a.pending.count == b.pending.count }

    /// The session a request from `client` on `model` at `now` belongs to: the client's latest on that model when
    /// it was active within `ContextTracker.idle`, else a new one.
    private mutating func index(client: String, model: String, at now: Date) -> Int {
        if let last = sessions.lastIndex(where: { $0.client == client }), sessions[last].model == model,
           now.timeIntervalSince(sessions[last].ended) < ContextTracker.idle {
            return last
        }
        sessions.append(AgentSession(client: client, model: model, started: now, ended: now))
        trim(now)
        return sessions.count - 1
    }

    private mutating func trim(_ now: Date) {
        let oldest = now.addingTimeInterval(-Double(Self.keepDays) * 86_400)
        sessions.removeAll { $0.ended < oldest }
        if sessions.count > Self.limit { sessions.removeFirst(sessions.count - Self.limit) }
    }

    /// One finished request.
    mutating func note(_ request: RequestStat, client: String, model: String, at now: Date = Date()) {
        let i = index(client: client, model: model, at: now)
        var session = sessions[i]
        session.ended = now
        session.requests += 1
        session.prompt += max(0, request.prompt)
        session.cached += min(max(0, request.cached), max(0, request.prompt))
        session.output += max(0, request.output)
        let reading = max(0, request.prefillMs ?? 0) / 1000
        let seconds = reading + max(0, request.decodeMs) / 1000
        session.busy += seconds
        if seconds > (session.slowest?.seconds ?? 0) {
            session.slowest = .init(seconds: seconds, reading: reading, prompt: request.prompt, cached: request.cached, output: request.output, at: now)
        }
        // Reports from this agent that came before its first request belong to it.
        let early = pending.filter { Self.same(agent: $0.agent, client: client) && now.timeIntervalSince($0.at) < Self.reportWindow }
        for report in early { session.toolCalls.add(report.tally) }
        pending.removeAll { Self.same(agent: $0.agent, client: client) || now.timeIntervalSince($0.at) >= Self.reportWindow }
        sessions[i] = session
    }

    /// One answer's tool calls, from `agent` (the request's User-Agent product). They go to that agent's session
    /// when it is active; with no name to go by, to the only session active now; else they wait a little for the
    /// session's first request.
    mutating func note(toolCalls tally: ToolCallTally, agent: String, at now: Date = Date()) {
        guard tally.calls > 0 else { return }
        let active = sessions.indices.filter { now.timeIntervalSince(sessions[$0].ended) < Self.reportWindow }
        let named = active.filter { Self.same(agent: agent, client: sessions[$0].client) }
        if let i = named.max(by: { sessions[$0].ended < sessions[$1].ended }) ?? (agent.isEmpty && active.count == 1 ? active.first : nil) {
            sessions[i].toolCalls.add(tally)
            return
        }
        pending.removeAll { now.timeIntervalSince($0.at) >= Self.reportWindow }
        if pending.count < 64 { pending.append((agent, tally, now)) }
    }

    /// The context meter saw `client`'s conversation compacted, or a prompt of it refused for not fitting.
    mutating func noteCompaction(client: String, model: String, at now: Date = Date()) {
        if let i = sessions.lastIndex(where: { $0.client == client && $0.model == model }) { sessions[i].compactions += 1 }
    }
    mutating func noteRefusal(client: String, model: String, at now: Date = Date()) {
        let i = index(client: client, model: model, at: now)
        sessions[i].refusals += 1
        sessions[i].ended = now
    }

    mutating func clear() { sessions = []; pending = [] }

    /// Whether a User-Agent's product names this client: Kapitsa names clients from the User-Agent, sometimes
    /// shortened ("claude-cli/2.1" → "claude"), so one starting with the other counts.
    static func same(agent: String, client: String) -> Bool {
        let a = agent.lowercased(), c = client.lowercased()
        guard !a.isEmpty, !c.isEmpty, c != "—" else { return false }
        return a.hasPrefix(c) || c.hasPrefix(a)
    }

    /// The product a User-Agent starts with ("claude-cli/2.1.3 (external)" → "claude-cli").
    static func product(ofUserAgent agent: String?) -> String {
        guard let agent else { return "" }
        return String(agent.trimmingCharacters(in: .whitespaces).prefix { $0 != "/" && $0 != " " && $0 != "(" })
    }
}

extension ToolCallTally {
    init(_ report: ToolCallMender.Report) {
        self.init()
        calls = report.calls
        mended = report.mended
        failed = report.failed
        for (fix, count) in report.fixes { fixes[fix.rawValue, default: 0] += count }
    }
}

/// The sessions, saved in sessions.json beside usage.json.
@MainActor
final class SessionStore: ObservableObject {
    static let shared = SessionStore()

    @Published private(set) var log = SessionLog()

    private static var url: URL { AppPaths.support.appendingPathComponent("sessions.json") }

    private init() {
        guard let data = try? Data(contentsOf: Self.url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let saved = try? decoder.decode([AgentSession].self, from: data) { log = SessionLog(saved) }
    }

    func update(_ change: (inout SessionLog) -> Void) {
        var copy = log
        change(&copy)
        guard copy != log else { return }
        log = copy
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(log.sessions) { try? data.write(to: Self.url, options: .atomic) }
    }
}
