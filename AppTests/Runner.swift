import Foundation

/// Nearloop's tests: a program built from the app's own code with this file in place of the app's entry point
/// (scripts/test.sh). Each test is an async function that throws when something is wrong.
struct Test {
    let name: String
    var timeout: TimeInterval = 30
    let run: @MainActor () async throws -> Void
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func expect(_ condition: Bool, _ message: @autoclosure () -> String, file: StaticString = #fileID, line: UInt = #line) throws {
    if !condition { throw TestFailure(description: "\(file):\(line): \(message())") }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ what: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    if actual != expected {
        throw TestFailure(description: "\(file):\(line): \(what.isEmpty ? "" : what + ": ")expected \(expected), got \(actual)")
    }
}

/// Waits until `condition` holds, checking every 50 ms; throws after `seconds`.
@MainActor
func waitFor(_ what: String, seconds: TimeInterval, _ condition: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { throw TestFailure(description: "timed out after \(Int(seconds)) s waiting for \(what)") }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}

@main
enum TestRunner {
    @MainActor
    static func main() async {
        let arguments = Set(CommandLine.arguments.dropFirst())
        var tests = RecoveryTests.all + GatewayTests.all + ToolRepairTests.all + JSONTextTests.all + ContextTests.all + AgentTests.all + SplashUpdateTests.all + SplashUpdaterTests.all + SplashInstallTests.all + SplashInstallTests.live + SplashOptionsTests.all + RemoteNetworkTests.all + LoopAdapterTests.all + LoopMeasureTests.all + DictationTests.all + DictateAnywhereTests.all + DictateAnywhereTests.live + SpeechModelTests.all + SpeechAudioTests.all + HelperLinesTests.all + SpeechCatalogTests.all + ChatThinkingTests.all + ZoomTests.all + CacheTests.all + CacheTests.drives + SessionTests.all + LogicTests.all + LogicTests.oqhLive + SystemMonitorTests.all + SystemMonitorTests.cores + SystemMonitorTests.thermals + SystemMonitorTests.fanControl + SystemMonitorTests.display + ChatNamingTests.all + SplashNewestTests.all + SplashPortTests.all + ReviewTests.all
        if arguments.contains("--engine") { tests += EngineTests.all }
        let only = ProcessInfo.processInfo.environment["NEARLOOP_TEST_FILTER"]
        if let only, !only.isEmpty { tests = tests.filter { $0.name.localizedCaseInsensitiveContains(only) } }
        // "2/3": the second of three parts, for running them side by side (each from a copy of the program with a name
        // of its own, which its settings go by).
        if let part = ProcessInfo.processInfo.environment["NEARLOOP_TEST_PART"]?.split(separator: "/").compactMap({ Int($0) }),
           part.count == 2, part[1] > 0 {
            tests = tests.enumerated().filter { $0.offset % part[1] == part[0] % part[1] }.map(\.element)
        }

        var failures: [(String, String)] = []
        let started = Date()
        for test in tests {
            let began = Date()
            do {
                try await withTimeout(test.timeout) { try await test.run() }
                print(String(format: "  ✓ %@ (%.2f s)", test.name, Date().timeIntervalSince(began)))
            } catch {
                print(String(format: "  ✗ %@ (%.2f s)\n      %@", test.name, Date().timeIntervalSince(began), "\(error)"))
                failures.append((test.name, "\(error)"))
            }
        }
        cleanUp()
        print(String(format: "\n%d tests, %d failed, %.1f s", tests.count, failures.count, Date().timeIntervalSince(started)))
        if !arguments.contains("--engine") {
            print("(The engine tests run with --engine and NEARLOOP_TEST_MODEL set to a small model's folder.)")
        }
        exit(failures.isEmpty ? 0 : 1)
    }

    /// Runs `body`, failing it after `seconds`, even when it is stuck where cancelling can't reach it.
    @MainActor
    static func withTimeout(_ seconds: TimeInterval, _ body: @escaping @MainActor () async throws -> Void) async throws {
        let work = Task { @MainActor in try await body() }
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            let once = Once()
            Task { @MainActor in
                do { try await work.value; if once.first() { continuation.resume(returning: .success(())) } }
                catch { if once.first() { continuation.resume(returning: .failure(error)) } }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.first() { continuation.resume(returning: .failure(TestFailure(description: "didn’t finish within \(Int(seconds)) s"))) }
            }
        }
        work.cancel()
        try result.get()
    }

    /// The tests' own folder and settings go when they finish.
    static func cleanUp() {
        try? FileManager.default.removeItem(at: AppPaths.support)
        UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
