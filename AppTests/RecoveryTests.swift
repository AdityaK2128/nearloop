import Darwin
import Foundation

/// When Nearloop restarts an engine by itself: after which ends (`RecoveryPolicy`), and when an engine that stops
/// answering counts as stuck rather than busy (`FreezeWatch`).
enum RecoveryTests {
    static func verdict(_ policy: RecoveryPolicy = RecoveryPolicy(), code: Int32?, asked: Bool = false, served: Bool = true,
                        froze: Bool = false, enabled: Bool = true, benchmarking: Bool = false, at now: Date = Date()) -> RecoveryPolicy.Verdict {
        policy.verdict(code: code, asked: asked, served: served, froze: froze, enabled: enabled, benchmarking: benchmarking, at: now)
    }

    static func sample(_ healthy: Bool, cpu: Double? = 10, log: UInt64? = 100, sent: UInt64 = 0, busy: Bool = false,
                       at seconds: TimeInterval) -> FreezeWatch.Sample {
        FreezeWatch.Sample(healthy: healthy, cpuSeconds: cpu, logSize: log, sentBytes: sent, busy: busy,
                           now: Date(timeIntervalSinceReferenceDate: seconds))
    }

    /// Feeds samples 3 seconds apart from `from` to `to`, each made by `make`; the time the watch first said stuck.
    static func stuckAt(_ watch: inout FreezeWatch, from: TimeInterval, to: TimeInterval,
                        _ make: (TimeInterval) -> FreezeWatch.Sample) -> TimeInterval? {
        var time = from
        while time <= to {
            if watch.stuck(after: make(time)) { return time }
            time += 3
        }
        return nil
    }

    static let all: [Test] = [
        Test(name: "a serving model that crashes is restarted") {
            // macOS ending it for memory (9), an abort (6), a bus error (10), a segmentation fault (11), error exits.
            for code: Int32 in [9, 6, 10, 11, 1, 101, 134, 137] {
                try expectEqual(verdict(code: code), .restart, "exit \(code)")
            }
        },

        Test(name: "an engine that was asked to stop, or stopped cleanly, is left stopped") {
            for code: Int32 in [0, 2, 15, 130, 143] {
                try expectEqual(verdict(code: code), .leave, "exit \(code)")
            }
            try expectEqual(verdict(code: 9, asked: true), .leave, "killed while Nearloop was stopping it")
        },

        Test(name: "a model that never finished loading isn't restarted") {
            try expectEqual(verdict(code: 6, served: false), .leave, "it would fail the same way again")
        },

        Test(name: "no restarts when Settings turns them off, or for a benchmark's model") {
            try expectEqual(verdict(code: 9, enabled: false), .leave, "turned off")
            try expectEqual(verdict(code: 9, benchmarking: true), .leave, "benchmark")
            try expectEqual(verdict(code: nil, froze: true, enabled: false), .leave, "stuck, turned off")
        },

        Test(name: "an engine Nearloop ended for being stuck is restarted") {
            try expectEqual(verdict(code: 9, froze: true), .restart, "with its status")
            try expectEqual(verdict(code: nil, froze: true), .restart, "without one")
            try expectEqual(verdict(code: 0, froze: true), .restart, "even a clean-looking end")
        },

        Test(name: "an end Nearloop can't read the status of is left alone") {
            // An engine started before the app was relaunched: someone may have quit it on purpose.
            try expectEqual(verdict(code: nil), .leave, "unknown status")
        },

        Test(name: "after three restarts in ten minutes Nearloop stops restarting") {
            var policy = RecoveryPolicy()
            let start = Date(timeIntervalSinceReferenceDate: 1_000)
            for minute in 0..<3 {
                let now = start.addingTimeInterval(Double(minute) * 60)
                try expectEqual(verdict(policy, code: 9, at: now), .restart, "restart \(minute + 1)")
                policy.noteRestart(at: now)
            }
            try expectEqual(verdict(policy, code: 9, at: start.addingTimeInterval(240)), .giveUp, "a fourth crash")
            // Ten minutes after the first, it has room again.
            try expectEqual(verdict(policy, code: 9, at: start.addingTimeInterval(601)), .restart, "later")
        },

        Test(name: "freeze watch: an engine that answers is never stuck") {
            var watch = FreezeWatch()
            let stuck = stuckAt(&watch, from: 0, to: 1_000) { sample(true, cpu: 10, at: $0) }
            try expect(stuck == nil, "said stuck at \(stuck ?? 0) s")
        },

        Test(name: "freeze watch: an engine that doesn't answer but works isn't stuck") {
            var watch = FreezeWatch()
            // CPU time keeps growing: a long prompt, an engine that answers its health check late.
            let stuck = stuckAt(&watch, from: 0, to: 1_000) { sample(false, cpu: $0 * 0.5, at: $0) }
            try expect(stuck == nil, "said stuck at \(stuck ?? 0) s")
        },

        Test(name: "freeze watch: silent and idle for 90 seconds is stuck") {
            var watch = FreezeWatch()
            let stuck = stuckAt(&watch, from: 0, to: 300) { sample(false, cpu: 10, at: $0) }
            try expectEqual(stuck, 90, "stuck at")
        },

        Test(name: "freeze watch: an engine with requests in progress gets five minutes") {
            var watch = FreezeWatch()
            let stuck = stuckAt(&watch, from: 0, to: 600) { sample(false, cpu: 10, busy: true, at: $0) }
            try expectEqual(stuck, 300, "stuck at")
        },

        Test(name: "freeze watch: a growing log or an answer going out counts as working") {
            var watch = FreezeWatch()
            let logging = stuckAt(&watch, from: 0, to: 600) { sample(false, cpu: 10, log: UInt64($0), at: $0) }
            try expect(logging == nil, "logging engine said stuck at \(logging ?? 0) s")
            watch.reset()
            let sending = stuckAt(&watch, from: 0, to: 600) { sample(false, cpu: 10, sent: UInt64($0), busy: true, at: $0) }
            try expect(sending == nil, "answering engine said stuck at \(sending ?? 0) s")
        },

        Test(name: "freeze watch: one sign of work or one answer starts the count again") {
            var watch = FreezeWatch()
            _ = stuckAt(&watch, from: 0, to: 60) { sample(false, cpu: 10, at: $0) }
            _ = watch.stuck(after: sample(false, cpu: 11, at: 63))   // a second of CPU
            let afterWork = stuckAt(&watch, from: 66, to: 300) { sample(false, cpu: 11, at: $0) }
            try expectEqual(afterWork, 153, "stuck 90 s after the work")
            watch.reset()
            _ = stuckAt(&watch, from: 0, to: 60) { sample(false, cpu: 10, at: $0) }
            _ = watch.stuck(after: sample(true, cpu: 10, at: 63))
            let afterAnswer = stuckAt(&watch, from: 66, to: 300) { sample(false, cpu: 10, at: $0) }
            try expectEqual(afterAnswer, 156, "stuck 90 s after it last answered")
        },

        Test(name: "freeze watch: CPU time reads for a running process, not for one that ended") {
            let busy = Process()
            busy.executableURL = URL(fileURLWithPath: "/bin/sh")
            busy.arguments = ["-c", "i=0; while [ $i -lt 300000 ]; do i=$((i+1)); done; sleep 5"]
            try busy.run()
            try await Task.sleep(nanoseconds: 500_000_000)
            let used = FreezeWatch.cpuSeconds(of: busy.processIdentifier) ?? 0
            try expect(used > 0.05, "a busy process used CPU time: \(used)")
            kill(busy.processIdentifier, SIGSTOP)
            let stopped = FreezeWatch.cpuSeconds(of: busy.processIdentifier) ?? 0
            try await Task.sleep(nanoseconds: 300_000_000)
            let later = FreezeWatch.cpuSeconds(of: busy.processIdentifier) ?? 0
            try expect(abs(later - stopped) < FreezeWatch.workingCPU / 10, "a stopped process uses none: \(stopped) → \(later)")
            kill(busy.processIdentifier, SIGKILL)
            busy.waitUntilExit()
            try expect(FreezeWatch.cpuSeconds(of: busy.processIdentifier) == nil, "an ended process has none")
        },
    ]
}
