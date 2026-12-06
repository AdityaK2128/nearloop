import Foundation

/// Usage › Sessions: how requests, tool calls and the context meter's notes become sessions.
enum SessionTests {
    static func request(_ prompt: Int, cached: Int = 0, output: Int = 100, reading: Double = 1000, writing: Double = 2000) -> RequestStat {
        RequestStat(id: 0, prompt: prompt, cached: cached, prefillMs: reading, output: output, decodeMs: writing,
                    tokensPerSecond: 50, finish: "stop", draftYield: nil)
    }
    static func calls(_ n: Int, failed: Int = 0) -> ToolCallTally {
        var tally = ToolCallTally()
        tally.calls = n
        tally.failed = failed
        return tally
    }

    static let all: [Test] = [
        Test(name: "sessions: one client's requests are a session until it is quiet or the model changes") {
            var log = SessionLog()
            let start = Date(timeIntervalSince1970: 1_000_000)
            log.note(request(10_000, cached: 0, output: 200), client: "claude", model: "A", at: start)
            log.note(request(12_000, cached: 9_000, output: 300, reading: 500, writing: 9000), client: "claude", model: "A", at: start.addingTimeInterval(60))
            log.note(request(3_000), client: "opencode", model: "A", at: start.addingTimeInterval(90))
            try expectEqual(log.sessions.count, 2, "two clients")
            let first = log.sessions[0]
            try expectEqual(first.requests, 2)
            try expectEqual(first.prompt, 22_000)
            try expectEqual(first.cached, 9_000)
            try expectEqual(first.output, 500)
            try expectEqual(first.ended, start.addingTimeInterval(60))
            try expectEqual(first.slowest?.seconds, 9.5, "the longest request")
            try expectEqual(SessionsCard.slowest(first.slowest!), "writing 300 tokens")
            try expectEqual(first.busy, 12.5)
            // Quiet for half an hour, or another model: a new session.
            log.note(request(10_000), client: "claude", model: "A", at: start.addingTimeInterval(60 + ContextTracker.idle + 1))
            log.note(request(10_000), client: "claude", model: "B", at: start.addingTimeInterval(60 + ContextTracker.idle + 2))
            try expectEqual(log.sessions.map(\.client), ["claude", "opencode", "claude", "claude"])
            try expectEqual(log.sessions.map(\.model), ["A", "A", "A", "B"])
        },
        Test(name: "sessions: tool calls go to the agent named by the User-Agent, and wait for its first request") {
            var log = SessionLog()
            let now = Date(timeIntervalSince1970: 2_000_000)
            try expectEqual(SessionLog.product(ofUserAgent: "claude-cli/2.1.3 (external, cli)"), "claude-cli")
            try expectEqual(SessionLog.product(ofUserAgent: "opencode"), "opencode")
            try expectEqual(SessionLog.product(ofUserAgent: nil), "")
            try expect(SessionLog.same(agent: "claude-cli", client: "claude"), "a shortened name")
            try expect(!SessionLog.same(agent: "codex", client: "claude"), "another agent")
            try expect(!SessionLog.same(agent: "", client: "claude"), "no name")
            // A report before the session's first request waits for it.
            log.note(toolCalls: calls(2), agent: "claude-cli", at: now)
            log.note(request(10_000), client: "claude", model: "A", at: now.addingTimeInterval(1))
            log.note(request(10_000), client: "codex", model: "A", at: now.addingTimeInterval(2))
            try expectEqual(log.sessions[0].toolCalls.calls, 2, "the early report")
            log.note(toolCalls: calls(3, failed: 1), agent: "codex_exec", at: now.addingTimeInterval(3))
            try expectEqual(log.sessions.map(\.toolCalls.calls), [2, 3], "a longer name of the client counts")
            try expectEqual(log.sessions[1].toolCalls.failed, 1)
            // With no name, and two sessions active, nobody is credited; with one active, that one is.
            log.note(toolCalls: calls(5), agent: "", at: now.addingTimeInterval(4))
            try expectEqual(log.sessions.map(\.toolCalls.calls), [2, 3])
            log.note(toolCalls: calls(4), agent: "", at: now.addingTimeInterval(2 + SessionLog.reportWindow - 0.5))
            try expectEqual(log.sessions.map(\.toolCalls.calls), [2, 7], "the only one still active")
        },
        Test(name: "sessions: compactions and refusals are noted; old sessions go") {
            var log = SessionLog()
            let now = Date(timeIntervalSince1970: 3_000_000)
            log.note(request(50_000), client: "pi", model: "A", at: now)
            log.noteCompaction(client: "pi", model: "A", at: now)
            log.noteRefusal(client: "pi", model: "A", at: now.addingTimeInterval(5))
            try expectEqual(log.sessions.count, 1)
            try expectEqual(SessionsCard.notes(log.sessions[0]), "compacted once · 1 prompt too long")
            for i in 0..<(SessionLog.limit + 5) {
                log.note(request(1_000), client: "c\(i)", model: "A", at: now.addingTimeInterval(Double(10 + i)))
            }
            try expectEqual(log.sessions.count, SessionLog.limit, "only the newest are kept")
            log.note(request(1_000), client: "late", model: "A", at: now.addingTimeInterval(Double(SessionLog.keepDays + 1) * 86_400))
            try expectEqual(log.sessions.map(\.client), ["late"], "and none older than the limit")
            try expectEqual(SessionsCard.duration(4.25), "4.2 s")
            try expectEqual(SessionsCard.duration(75), "1 min 15 s")
            try expectEqual(SessionsCard.duration(3 * 3600 + 120), "3 h 2 min")
        },
    ]
}
