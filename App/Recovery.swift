import Darwin
import Foundation

/// When Nearloop starts a model's engine again by itself (Settings › Server › Restart the Model If It Stops), so an
/// agent working through a long task carries on after an engine crash or freeze instead of failing until someone
/// notices. These are the decisions alone, apart from the processes, so the tests can check them.
struct RecoveryPolicy {
    /// How an engine ends when it was asked to: a clean exit, an interrupt or a terminate, also as a shell reports
    /// them (128 + the signal). Any other end of a model that was serving is a crash: macOS ending it when memory
    /// runs out (9), an abort (6), a segmentation fault (11), an error exit.
    static let deliberate: Set<Int32> = [0, 2, 15, 130, 143]
    /// Restarts allowed within `window`; an engine that keeps failing is then left stopped.
    static let limit = 3
    static let window: TimeInterval = 600

    enum Verdict: Equatable { case restart, leave, giveUp }

    private(set) var restarts: [Date] = []

    /// What to do about an engine that ended. `code` is its exit status (nil when Nearloop didn't start it in this
    /// run of the app, so it can't tell); `froze` that Nearloop ended it because it stopped working (`FreezeWatch`).
    func verdict(code: Int32?, asked: Bool, served: Bool, froze: Bool, enabled: Bool, benchmarking: Bool,
                 at now: Date = Date()) -> Verdict {
        // Stopped on purpose, never got going (a model that doesn't load fails the same way again), turned off, or
        // a benchmark's model, whose run reports the failure itself.
        if asked || !served || !enabled || benchmarking { return .leave }
        if !froze {
            guard let code, !Self.deliberate.contains(code) else { return .leave }
        }
        return restarts.filter { now.timeIntervalSince($0) < Self.window }.count >= Self.limit ? .giveUp : .restart
    }

    mutating func noteRestart(at now: Date = Date()) {
        restarts = restarts.filter { now.timeIntervalSince($0) < Self.window } + [now]
    }
}

/// Tells an engine that has stopped working from one that is only busy. It counts as stuck when it hasn't answered
/// its health check for a while and nothing shows it working all that time: no CPU time used, nothing logged, no
/// answer reaching an app. An engine with requests in progress gets longer, as a long prompt can keep an engine
/// from answering its health check.
struct FreezeWatch {
    static let idleLimit: TimeInterval = 90
    static let busyLimit: TimeInterval = 300
    /// CPU time between two samples (3 seconds apart) that counts as working: a stuck process uses none.
    static let workingCPU = 0.05

    struct Sample {
        var healthy: Bool
        /// The engine's CPU time so far, in seconds; nil when it can't be read.
        var cpuSeconds: Double?
        var logSize: UInt64?
        /// Bytes the gateway has passed from the engine to apps so far.
        var sentBytes: UInt64
        /// Requests are in progress.
        var busy: Bool
        var now: Date
    }

    /// Since when the engine has shown no sign of working without answering; nil while it answers.
    private(set) var stillSince: Date?
    private var last: Sample?

    /// Takes one sample; true when the engine counts as stuck.
    mutating func stuck(after sample: Sample) -> Bool {
        defer { last = sample }
        guard !sample.healthy else { stillSince = nil; return false }
        var working = false
        if let last {
            if let now = sample.cpuSeconds, let then = last.cpuSeconds, now - then >= Self.workingCPU { working = true }
            if let now = sample.logSize, let then = last.logSize, now != then { working = true }
            if sample.sentBytes != last.sentBytes { working = true }
        }
        if working || stillSince == nil { stillSince = sample.now }
        let limit = sample.busy ? Self.busyLimit : Self.idleLimit
        return sample.now.timeIntervalSince(stillSince ?? sample.now) >= limit
    }

    mutating func reset() { stillSince = nil; last = nil }

    /// A process's CPU time so far (user and system), in seconds; nil when it can't be read (it ended, or belongs to
    /// another user).
    static func cpuSeconds(of pid: Int32) -> Double? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        guard result == 0 else { return nil }
        // In Mach time units, which are not nanoseconds on Apple silicon.
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(info.ri_user_time + info.ri_system_time) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}
