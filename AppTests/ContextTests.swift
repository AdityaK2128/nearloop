import Foundation

/// How full each agent's conversation is (`ContextTracker`): growth, side requests, compacting, refusals.
enum ContextTests {
    static func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 10_000 + seconds) }

    static let all: [Test] = [
        Test(name: "context: a conversation's size is its last request, and side requests don't count") {
            var tracker = ContextTracker()
            tracker.note(client: "claude", prompt: 20_000, output: 500, at: at(0))
            tracker.note(client: "claude", prompt: 26_000, output: 800, at: at(10))
            try expectEqual(tracker.sessions["claude"]?.used, 26_800, "grows")
            tracker.note(client: "claude", prompt: 600, output: 20, at: at(12))       // a title: too small to be one
            tracker.note(client: "claude", prompt: 2_000, output: 30, at: at(14))     // a side check
            try expectEqual(tracker.sessions["claude"]?.used, 26_800, "side requests leave it")
            tracker.note(client: "claude", prompt: 30_000, output: 100, at: at(20))
            try expectEqual(tracker.sessions["claude"]?.used, 30_100, "back to the conversation")
            try expect(tracker.sessions["claude"]?.compaction == nil, "no compaction")
            tracker.note(client: "pi", prompt: 5_000, output: 100, at: at(21))
            try expectEqual(tracker.active(at: at(22)).map(\.client), ["claude", "pi"], "fullest first")
            try expect(tracker.active(at: at(22 + ContextTracker.idle)).isEmpty, "quiet for half an hour: gone")
        },

        Test(name: "context: requests that stay much shorter mean the agent compacted") {
            var tracker = ContextTracker()
            tracker.note(client: "claude", prompt: 52_000, output: 1_000, at: at(0))
            tracker.note(client: "claude", prompt: 18_000, output: 900, at: at(5))
            try expectEqual(tracker.sessions["claude"]?.used, 53_000, "one shorter request could be a side one")
            tracker.note(client: "claude", prompt: 19_500, output: 400, at: at(9))
            let compaction = try unwrap(tracker.sessions["claude"]?.compaction)
            try expectEqual(compaction.from, 53_000, "from")
            try expectEqual(compaction.to, 19_900, "to")
            try expectEqual(tracker.sessions["claude"]?.used, 19_900, "the meter follows")
            // An agent with a small prompt of its own compacts far down: three in a row then.
            var small = ContextTracker()
            small.note(client: "pi", prompt: 60_000, output: 0, at: at(0))
            small.note(client: "pi", prompt: 3_000, output: 0, at: at(1))
            small.note(client: "pi", prompt: 3_500, output: 0, at: at(2))
            try expect(small.sessions["pi"]?.compaction == nil, "two tiny ones could be side requests")
            small.note(client: "pi", prompt: 4_000, output: 0, at: at(3))
            try expectEqual(small.sessions["pi"]?.compaction?.to, 4_000, "the third: compacted")
        },

        Test(name: "context: a prompt refused for not fitting is shown on its conversation") {
            try expectEqual(ContextTracker.refusal(in: "[kapitsa] chat: refused a 20610-token prompt: the context window is 8192"), 20_610, "Kapitsa's line")
            try expect(ContextTracker.refusal(in: "[kapitsa] chat: prompt 7501 (cached 0) in 4176 ms") == nil, "another line")
            var tracker = ContextTracker()
            tracker.note(client: "claude", prompt: 60_000, output: 0, at: at(0))
            tracker.note(client: "pi", prompt: 5_000, output: 0, at: at(1))
            tracker.refused(prompt: 70_000, client: nil, at: at(2))
            try expectEqual(tracker.sessions["claude"]?.refused?.prompt, 70_000, "the fullest one, when the engine didn't say")
            try expectEqual(tracker.sessions["claude"]?.used, 70_000, "as large as it got")
            tracker.note(client: "claude", prompt: 20_000, output: 0, at: at(3))
            tracker.note(client: "claude", prompt: 21_000, output: 0, at: at(4))
            try expect(tracker.sessions["claude"]?.refused == nil, "gone once it compacted")
        },
    ]

    static func unwrap<T>(_ value: T?, file: StaticString = #fileID, line: UInt = #line) throws -> T {
        guard let value else { throw TestFailure(description: "\(file):\(line): nothing there") }
        return value
    }
}
