import Darwin
import Foundation

/// With a real engine and model (scripts/test.sh --engine, with NEARLOOP_TEST_MODEL set to a small model's folder):
/// loads the model as the app does, crashes the engine and then freezes it, and checks that Nearloop starts it again
/// on the same port while requests wait. The memory check applies as for any load, so pick a model that fits.
enum EngineTests {
    static var all: [Test] {
        var tests = [
            Test(name: "engine: a crashed or stuck engine is restarted on the same port, and requests carry on", timeout: 900) {
                try await crashAndFreeze()
            },
        ]
        // With NEARLOOP_TEST_AGENT_MODEL set too: the whole agent test on that model, as Benchmarks runs it.
        if ProcessInfo.processInfo.environment["NEARLOOP_TEST_AGENT_MODEL"].map({ !$0.isEmpty }) == true {
            tests.append(Test(name: "engine: the agent test runs to an agent-ready score", timeout: 1500) { try await agentTest() })
        }
        return tests
    }

    /// This run's own settings (the test program's, not the app's): a free port, no SSD prompt cache, and the
    /// engine's logs and caches in the run's folder. Returns the port.
    static func prepare() throws -> Int {
        let defaults = UserDefaults.standard
        let port = try unusedPort()
        defaults.set(port, forKey: "port")
        defaults.set("0", forKey: "diskCache")
        defaults.set(1, forKey: "slots")
        defaults.set(AppPaths.folder("engine").path, forKey: "runtimeFolder")
        return port
    }

    static func model(at path: String) throws -> LocalModel {
        let folder = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let model = ModelScanner.scan(libraries: [folder], verified: [:])
            .first(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == folder }) else {
            throw TestFailure(description: "no model at \(folder)")
        }
        return model
    }

    @MainActor
    static func agentTest() async throws {
        let path = ProcessInfo.processInfo.environment["NEARLOOP_TEST_AGENT_MODEL"] ?? ""
        _ = try prepare()
        let model = try model(at: path)
        let runner = BenchmarkRunner.shared
        var finished = false
        print("      agent test of \(model.name)…")
        try runner.runAgentTest(model) { finished = true }
        try await waitFor("the agent test", seconds: 1400) { finished }
        try expect(runner.outcome == "Agent test complete.", "outcome: \(runner.outcome ?? "none"); \(runner.lines.suffix(3))")
        let result = try unwrap(BenchmarkStore.agentResults(models: [model]).first, "an agent result")
        try expectEqual(result.tasks.count, AgentBenchmark.tasks.count, "every task graded")
        let score = result.score
        print("      score \(score.total) (\(score.grade)): tools \(result.right) right + \(result.mended) mended of \(result.tasks.count); "
              + "read \(result.readTokens ?? 0) tokens at \(Int(result.readingSpeed ?? 0)) tok/s; writing \(Int(result.writing ?? 0)) tok/s; "
              + "context \(result.usable)")
        for task in result.tasks { print("        \(task.outcome.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)) \(task.name)") }
        try expect(ServerController.shared.record == nil, "the model was stopped after")
    }

    @MainActor
    static func crashAndFreeze() async throws {
        guard let path = ProcessInfo.processInfo.environment["NEARLOOP_TEST_MODEL"], !path.isEmpty else {
            throw TestFailure(description: "set NEARLOOP_TEST_MODEL to the folder of a small model the engine runs")
        }
        let port = try prepare()
        let model = try model(at: path)
        let context = ModelScanner.contexts.first { model.contexts.contains($0.0) }?.0 ?? model.contexts.first ?? "8k"
        let server = ServerController.shared
        defer { if server.owned { server.stopAndWait() } }

        print("      loading \(model.name) (\(context)) on port \(port)…")
        try server.start(model, context: context, port: port, remember: false)
        try await waitUntilServing(server, seconds: 300)
        try await ask(port)

        // Tool calls through the gateway's mender, read by URLSession as an agent's HTTP client reads them.
        var calls = try await askWithTools(port, stream: false)
        calls += try await askWithTools(port, stream: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        let counted = UsageStore.shared.all.toolCalls[model.name]?.calls ?? 0
        try expectEqual(counted, calls, "tool calls counted for \(model.name)")
        // The same requests as one session of this test program, with its tool calls credited to it by User-Agent.
        let session = try unwrap(SessionStore.shared.log.sessions.last { $0.model == model.name }, "a session on \(model.name)")
        print("      session: \(session.client.isEmpty ? "unidentified" : session.client), \(session.requests) requests, \(session.toolCalls.calls) tool calls, slowest \(SessionsCard.duration(session.slowest?.seconds ?? 0))")
        try expect(session.requests >= 3, "the requests: \(session.requests)")
        try expectEqual(session.toolCalls.calls, calls, "the session's tool calls")

        // A crash, as when macOS ends the engine for memory: a request sent at once waits for the restart.
        let crashed = try unwrap(server.record?.pid, "the engine's process")
        let crashedAt = Date()
        kill(crashed, SIGKILL)
        try await ask(port)
        print(String(format: "      crash: answered %.1f s later, by the restarted engine", Date().timeIntervalSince(crashedAt)))
        try expect(server.record != nil && server.record?.pid != crashed, "a new engine runs")
        try expectEqual(server.record?.port, port, "on the same port")
        try expect(AppStore.shared.notice.contains("restarted"), "Nearloop says so: \(AppStore.shared.notice)")

        // Stuck: the engine stops answering and does nothing, as a deadlocked one does.
        let stuck = try unwrap(server.record?.pid, "the restarted engine's process")
        let stuckAt = Date()
        kill(stuck, SIGSTOP)
        try await waitFor("the stuck engine to be ended", seconds: FreezeWatch.idleLimit + 60) { server.record?.pid != stuck }
        try await waitUntilServing(server, seconds: 300)
        try await ask(port)
        print(String(format: "      stuck: restarted and answering %.0f s later", Date().timeIntervalSince(stuckAt)))
        try expect(kill(stuck, 0) != 0, "the stuck engine is gone")

        // Stopped on purpose: it stays stopped, and the port is free again.
        server.stop()
        try await waitFor("the model to stop", seconds: 30) { server.phase == .stopped }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        try expect(server.record == nil && server.phase == .stopped, "not restarted after a stop: \(server.phase)")
        try expect(ServerController.portFree(port), "port \(port) is free")
    }

    @MainActor
    static func waitUntilServing(_ server: ServerController, seconds: TimeInterval) async throws {
        try await waitFor("the model to be ready", seconds: seconds) {
            if case .failed = server.phase { return true }
            return server.phase == .ready && server.restarting == nil
        }
        if case .failed(let reason) = server.phase { throw TestFailure(description: "the model failed: \(reason)") }
    }

    /// A short chat request through Nearloop's port, as an agent sends one; throws unless it is answered.
    static func ask(_ port: Int) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": ServeSettings.anyModel, "max_tokens": 8, "temperature": 0,
            "messages": [["role": "user", "content": "Reply with the word OK."]],
            "chat_template_kwargs": ["enable_thinking": false],
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, (try? json(data))?["choices"] != nil else {
            throw TestFailure(description: "the request got \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
    }

    /// A request offering a tool, as an agent sends one; returns how many calls came back, each checked to be
    /// valid JSON for an object.
    static func askWithTools(_ port: Int, stream: Bool) async throws -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": ServeSettings.anyModel, "max_tokens": 200, "temperature": 0, "stream": stream,
            "messages": [["role": "user", "content": "Use the read_file tool to read notes.txt."]],
            "tools": [["type": "function", "function": ["name": "read_file", "description": "Reads a file",
                                                      "parameters": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]]]]],
            "chat_template_kwargs": ["enable_thinking": false],
        ] as [String: Any])
        var calls: [ChatToolCall] = []
        if stream {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            try expectEqual((response as? HTTPURLResponse)?.statusCode, 200, "stream status")
            var pieces: [Int: ChatToolCall] = [:], done = false
            for try await line in bytes.lines where line.hasPrefix("data: ") {
                let payload = line.dropFirst(6)
                if payload == "[DONE]" { done = true; continue }
                let chunk = try json(Data(payload.utf8))
                for choice in chunk["choices"] as? [[String: Any]] ?? [] {
                    ChatToolCall.add((choice["delta"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? [], to: &pieces)
                }
            }
            try expect(done, "the stream ended with [DONE]")
            calls = pieces.keys.sorted().map { pieces[$0]! }
        } else {
            let (data, response) = try await URLSession.shared.data(for: request)
            try expectEqual((response as? HTTPURLResponse)?.statusCode, 200, "status")
            let message = ((try json(data))["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
            for call in message?["tool_calls"] as? [[String: Any]] ?? [] {
                let function = call["function"] as? [String: Any] ?? [:]
                calls.append(ChatToolCall(id: call["id"] as? String ?? "", name: function["name"] as? String ?? "", arguments: function["arguments"] as? String ?? ""))
            }
        }
        for call in calls {
            try expect(ToolRepair.parseObject(call.arguments)?.mended == false, "valid arguments: \(call.arguments)")
        }
        print("      tools\(stream ? ", streamed" : ""): \(calls.isEmpty ? "no call" : calls.map { "\($0.name)(\($0.arguments))" }.joined(separator: ", "))")
        return calls.count
    }

    static func unwrap<T>(_ value: T?, _ what: String) throws -> T {
        guard let value else { throw TestFailure(description: "no \(what)") }
        return value
    }
}
