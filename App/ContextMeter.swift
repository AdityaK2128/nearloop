import SwiftUI

/// How full each agent's conversation is on the loaded model, from the requests the engine finished: an agent
/// sends its whole conversation with every request, so the size of its last one is how much of the context it
/// holds. Agents also send small side requests (a title, a check on a tool's output), which say nothing about the
/// conversation and are left out. When an agent compacts (summarizes its conversation to go on in less room), its
/// requests stay much shorter from then on; that is noted, so a meter that dropped says why. A prompt the engine
/// refused for not fitting is noted too.
struct ContextTracker: Equatable {
    struct Session: Equatable, Identifiable {
        var id: String { client }
        /// The app or agent, as the engine named it; "" when it couldn't be told.
        let client: String
        /// Tokens the conversation held at its last request: what was read and what was written.
        var used: Int
        var updated: Date
        var compaction: Compaction?
        var refused: Refusal?
        /// Shorter requests in a row since the last full-size one.
        var shorter = 0
    }

    struct Compaction: Equatable {
        let from: Int
        let to: Int
        let at: Date
    }

    struct Refusal: Equatable {
        let prompt: Int
        let at: Date
    }

    private(set) var sessions: [String: Session] = [:]

    /// Smaller requests aren't a conversation.
    static let minimum = 1_000
    /// A request under this share of the conversation is a side request, or the first after compacting.
    static let shorterShare = 0.6
    /// One under this share is far more likely a side request: it takes one more in a row to count as compacting.
    static let sideShare = 0.1
    /// A conversation quiet this long is over; the agent's next one starts afresh.
    static let idle: TimeInterval = 1800
    /// From this share of the context on, the meter warns.
    static let warnShare = 0.8

    /// One finished request.
    mutating func note(client: String, prompt: Int, output: Int, at now: Date = Date()) {
        guard prompt >= Self.minimum else { return }
        let total = prompt + max(0, output)
        guard var session = sessions[client], now.timeIntervalSince(session.updated) < Self.idle else {
            sessions[client] = Session(client: client, used: total, updated: now)
            return
        }
        let previous = Double(session.used)
        if Double(prompt) >= previous * Self.shorterShare {
            session.used = total
            session.shorter = 0
            session.refused = nil
        } else {
            session.shorter += 1
            if session.shorter >= (Double(prompt) >= previous * Self.sideShare ? 2 : 3) {
                session.compaction = Compaction(from: session.used, to: total, at: now)
                session.used = total
                session.shorter = 0
                session.refused = nil
            }
        }
        session.updated = now
        sessions[client] = session
    }

    /// The engine refused a prompt for not fitting the context. Whose it was: `client` when the engine said, else
    /// the fullest conversation.
    mutating func refused(prompt: Int, client: String?, at now: Date = Date()) {
        let key = client.flatMap { sessions[$0] != nil ? $0 : nil }
            ?? sessions.values.filter { now.timeIntervalSince($0.updated) < Self.idle }.max { $0.used < $1.used }?.client
            ?? client ?? ""
        var session = sessions[key] ?? Session(client: key, used: prompt, updated: now)
        session.used = max(session.used, prompt)
        session.refused = Refusal(prompt: prompt, at: now)
        session.updated = now
        sessions[key] = session
    }

    mutating func reset() { sessions = [:] }

    /// Conversations active in the last half hour, fullest first.
    func active(at now: Date = Date()) -> [Session] {
        sessions.values.filter { now.timeIntervalSince($0.updated) < Self.idle }
            .sorted { $0.used != $1.used ? $0.used > $1.used : $0.client < $1.client }
    }

    /// The prompt size in a refusal Kapitsa logs ("chat: refused a 20610-token prompt: the context window is 8192").
    static func refusal(in line: String) -> Int? {
        guard line.contains("refused a"), line.contains("context") else { return nil }
        let match = line.range(of: #"refused an? (\d+)-token prompt"#, options: .regularExpression)
        return match.flatMap { Int(line[$0].filter(\.isNumber)) }
    }
}

/// Home's meters: each agent's conversation against the context the loaded model has room for.
struct ContextMeters: View {
    let sessions: [ContextTracker.Session]
    let capacity: Int
    let live: LiveActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Context in Use").font(.headline)
            ForEach(sessions) { session in
                Meter(session: session, capacity: capacity, reading: reading(session))
            }
        }
    }

    /// The prompt being read now, when it is this conversation's next request.
    private func reading(_ session: ContextTracker.Session) -> Int? {
        guard live.state != .idle, live.client == session.client, let prompt = live.prompt,
              Double(prompt) >= Double(session.used) * ContextTracker.shorterShare else { return nil }
        return prompt
    }

    private struct Meter: View {
        let session: ContextTracker.Session
        let capacity: Int
        let reading: Int?

        var body: some View {
            let used = max(session.used, reading ?? 0)
            let share = min(1, Double(used) / Double(max(1, capacity)))
            let color: Color = session.refused != nil || share >= 0.95 ? .red : share >= ContextTracker.warnShare ? .orange : .accentColor
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Label(session.client.isEmpty ? "An app" : session.client, systemImage: "text.bubble").font(.callout.weight(.medium))
                    Spacer()
                    if reading != nil { Text("reading").font(.caption).foregroundStyle(.tertiary) }
                    Text("\(compactTokens(used)) of \(compactTokens(capacity)) used")
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule().fill(color).frame(width: max(6, proxy.size.width * share))
                    }
                }.frame(height: 6)
                .animation(.snappy, value: used)
                if let note { note.font(.caption).foregroundStyle(session.refused != nil ? .red : share >= ContextTracker.warnShare ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true) }
            }
            .help("The conversation’s last request: the prompt it sent and what the model wrote. The context is what the loaded model has room for on this Mac.")
        }

        private var note: Text? {
            if let refused = session.refused {
                return Text("The model refused a \(compactTokens(refused.prompt))-token prompt: it doesn’t fit the \(compactTokens(capacity)) context. The agent needs to compact its conversation or start a new one, or load the model with a longer context.")
            }
            let share = Double(max(session.used, reading ?? 0)) / Double(max(1, capacity))
            if share >= ContextTracker.warnShare {
                return Text("Nearly full: the agent will soon compact its conversation, or its next requests won’t fit.")
            }
            if let compaction = session.compaction {
                return Text("Compacted \(compaction.at.formatted(.relative(presentation: .named))): \(compactTokens(compaction.from)) → \(compactTokens(compaction.to))")
            }
            return nil
        }
    }
}
