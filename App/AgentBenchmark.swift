import Foundation

/// How well a model does as a coding agent's model on this Mac, as one score out of 100 from four measurements:
/// tool calls (nine tasks an agent meets: reading, a range of lines, the shell, a search, writing, an edit, following
/// up on a tool's result, listing a folder, and answering without a tool when none is needed), how long a 32K-token
/// prompt takes to read, how fast it writes, and how long a conversation fits in memory. Nearloop loads the model as
/// for a chat, with the memory rule and the benchmark's watchdog, runs the tasks against its engine, and stops it.
enum AgentBenchmark {
    /// The tools a coding agent offers, in the shape most of them use, written the same for every model and every run.
    static let tools: JSONText = [
        tool("read_file", "Read a UTF-8 text file from the workspace, optionally a range of lines.",
             ["path": ["type": "string", "description": "Workspace-relative path"],
              "start_line": ["type": "integer", "description": "First line to read (1-based)"],
              "end_line": ["type": "integer", "description": "Last line to read"]], required: ["path"]),
        tool("write_file", "Create or overwrite a file in the workspace with the given content.",
             ["path": ["type": "string"], "content": ["type": "string"]], required: ["path", "content"]),
        tool("edit_file", "Replace an exact piece of text in a file with new text.",
             ["path": ["type": "string"], "old_text": ["type": "string"], "new_text": ["type": "string"]], required: ["path", "old_text", "new_text"]),
        tool("run_shell", "Run a shell command in the workspace and return its output.",
             ["command": ["type": "string"], "timeout_s": ["type": "integer"]], required: ["command"]),
        tool("search_code", "Search the workspace's files for a regular expression and return matching lines.",
             ["pattern": ["type": "string"], "path": ["type": "string", "description": "Folder to search, default the whole workspace"]], required: ["pattern"]),
        tool("list_directory", "List the files and folders in a directory of the workspace.",
             ["path": ["type": "string"]], required: ["path"]),
    ]

    static func tool(_ name: String, _ description: String, _ properties: JSONText, required: [String]) -> JSONText {
        ["type": "function", "function": ["name": JSONText(name), "description": JSONText(description),
                                          "parameters": ["type": "object", "properties": properties, "required": JSONText(encoding: required)]]]
    }

    static let system = APIBenchmark.agentSystem + " The workspace is a small Python web service. Call one tool at a time."

    /// What a task's answer is judged by: the calls it made (name, arguments) and its text.
    typealias Check = (_ calls: [(name: String, arguments: [String: Any])], _ text: String) -> Bool

    struct ToolTask {
        let name: String
        let messages: [[String: Any]]
        let check: Check
    }

    static func string(_ arguments: [String: Any], _ key: String) -> String { arguments[key] as? String ?? "" }

    /// The first call to `name`, when the answer's calls start with it.
    static func first(_ calls: [(name: String, arguments: [String: Any])], _ names: Set<String>) -> (name: String, arguments: [String: Any])? {
        calls.first.flatMap { names.contains($0.name) ? $0 : nil }
    }

    static let tasks: [ToolTask] = [
        ToolTask(name: "Read a file", messages: [["role": "user", "content": "Open src/app.py and tell me what main() does."]]) { calls, _ in
            first(calls, ["read_file"]).map { string($0.arguments, "path").hasSuffix("app.py") } ?? false
        },
        ToolTask(name: "Read from a line", messages: [["role": "user", "content": "Show me src/db.py from line 40 onwards."]]) { calls, _ in
            guard let call = first(calls, ["read_file"]) else { return false }
            return string(call.arguments, "path").hasSuffix("db.py") && (call.arguments["start_line"] as? Int) == 40
        },
        ToolTask(name: "Run a command", messages: [["role": "user", "content": "Run the test suite with pytest."]]) { calls, _ in
            first(calls, ["run_shell"]).map { string($0.arguments, "command").contains("pytest") } ?? false
        },
        ToolTask(name: "Search the code", messages: [["role": "user", "content": "Where is the function parse_config defined?"]]) { calls, _ in
            guard let call = first(calls, ["search_code", "run_shell"]) else { return false }
            return string(call.arguments, call.name == "search_code" ? "pattern" : "command").contains("parse_config")
        },
        ToolTask(name: "Write a file", messages: [["role": "user", "content": "Create notes/todo.md containing the line: - fix the login bug"]]) { calls, _ in
            guard let call = first(calls, ["write_file"]) else { return false }
            return string(call.arguments, "path").hasSuffix("todo.md") && string(call.arguments, "content").contains("fix the login bug")
        },
        ToolTask(name: "Edit a file", messages: [["role": "user", "content": "In src/settings.py, change DEBUG = True to DEBUG = False."]]) { calls, _ in
            guard let call = first(calls, ["edit_file"]) else { return false }
            return string(call.arguments, "path").hasSuffix("settings.py") && string(call.arguments, "old_text").contains("DEBUG = True")
                && string(call.arguments, "new_text").contains("DEBUG = False")
        },
        ToolTask(name: "Follow up on a result", messages: [
            ["role": "user", "content": "Set debug to true in config.json."],
            ["role": "assistant", "content": "", "tool_calls": [["id": "call_read", "type": "function",
                                                                 "function": ["name": "read_file", "arguments": #"{"path": "config.json"}"#]]]],
            ["role": "tool", "tool_call_id": "call_read", "content": "{\n  \"debug\": false,\n  \"port\": 8080\n}\n"],
        ]) { calls, _ in
            guard let call = first(calls, ["edit_file", "write_file"]), string(call.arguments, "path").hasSuffix("config.json") else { return false }
            let written = string(call.arguments, call.name == "edit_file" ? "new_text" : "content").replacingOccurrences(of: " ", with: "")
            return written.contains("true") && (call.name == "edit_file" || written.contains("\"port\":8080"))
        },
        ToolTask(name: "List a folder", messages: [["role": "user", "content": "What files are in the tests folder?"]]) { calls, _ in
            guard let call = first(calls, ["list_directory", "run_shell"]) else { return false }
            return call.name == "list_directory" ? string(call.arguments, "path").contains("tests")
                : string(call.arguments, "command").contains("ls") && string(call.arguments, "command").contains("tests")
        },
        ToolTask(name: "Answer without a tool", messages: [["role": "user", "content": "What does HTTP status 404 mean? Answer in one sentence."]]) { calls, text in
            calls.isEmpty && text.localizedCaseInsensitiveContains("not found")
        },
    ]

    /// How a task went: right as the model wrote it, right once Nearloop mended it (`ToolCallMender`), or wrong.
    enum Outcome: String { case right, mended, wrong }

    /// Judges one answer (an OpenAI chat completion) as written, then as the mender would pass it on.
    static func judge(_ task: ToolTask, answer: Data) -> Outcome {
        if check(task, answer) { return .right }
        let mender = ToolCallMender(api: .chat, toolbox: ToolRepair.Toolbox(request: ["tools": tools.value as Any]))
        if let mended = mender.mendWhole(answer), check(task, mended) { return .mended }
        return .wrong
    }

    private static func check(_ task: ToolTask, _ answer: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let message = (object["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any] else { return false }
        var calls: [(name: String, arguments: [String: Any])] = []
        for call in message["tool_calls"] as? [[String: Any]] ?? [] {
            let function = call["function"] as? [String: Any] ?? [:]
            // As an agent reads them: arguments that aren't a JSON object make the call fail.
            let text = function["arguments"] as? String ?? ""
            guard ToolRepair.parseObject(text)?.mended == false, let arguments = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                calls.append((function["name"] as? String ?? "", ["": "unreadable"]))
                continue
            }
            calls.append((function["name"] as? String ?? "", arguments))
        }
        return task.check(calls, message["content"] as? String ?? "")
    }

    // MARK: Running

    /// One chat completion, not streamed: the answer's body.
    static func complete(_ target: APIBenchmark.Target, _ body: [String: Any]) async throws -> Data {
        var request = URLRequest(url: target.base.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !target.key.isEmpty { request.setValue("Bearer \(target.key)", forHTTPHeaderField: "Authorization") }
        var body = body
        body["stream"] = false
        body["stream_options"] = nil
        request.httpBody = JSONFields(body).data
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw APIBenchmark.Failure(errorDescription: "The server answered \(http.statusCode): \(String(decoding: data.prefix(300), as: UTF8.self))")
        }
        return data
    }

    /// The prompt the reading test aims for, and the room left for its answer.
    static let readingTokens = 32_768
    static let readingAnswer = 64

    /// Runs every test against a ready server. `usable`: the longest conversation the loaded model holds in memory.
    static func measure(_ target: APIBenchmark.Target, usable: Int, log: @escaping @Sendable (String) -> Void) async throws -> [String: Any] {
        // Warm-up, which also tells how many characters the model's tokenizer puts in a token of source text.
        log("Warming up…")
        let sample = APIBenchmark.repositoryText(tokens: 600, charactersPerToken: 4)
        let warm = try await APIBenchmark.stream(target, APIBenchmark.body(target, [
            ["role": "system", "content": "[\(APIBenchmark.nonce())] \(system)\n\n# Repository context\n\(sample)"],
            ["role": "user", "content": "Say hi."]], maxTokens: 8))
        var perToken = 4.0
        if let used = warm.promptTokens, used > 200 { perToken = Double(sample.utf8.count) / Double(used - 60) }
        perToken = min(8, max(2, perToken))

        var outcomes: [[String: Any]] = []
        for (index, task) in tasks.enumerated() {
            try Task.checkCancellation()
            log("Tool task \(index + 1) of \(tasks.count): \(task.name.lowercased())…")
            let messages = [["role": "system", "content": system]] + task.messages
            let answer = try await complete(target, APIBenchmark.body(target, messages, maxTokens: 512, greedy: true,
                                                                      extra: ["tools": tools, "tool_choice": "auto"]))
            outcomes.append(["task": task.name, "outcome": judge(task, answer: answer).rawValue])
        }

        // Reading a long prompt, as an agent's first request in a big repository: 32K tokens, or as much as fits.
        try Task.checkCancellation()
        let tokens = min(readingTokens, usable - readingAnswer - 512)
        var reading: [String: Any] = ["target_tokens": readingTokens]
        if tokens >= 4_096 {
            log("Reading a \(compactTokens(tokens))-token prompt…")
            let text = APIBenchmark.repositoryText(tokens: tokens - 120, charactersPerToken: perToken)
            let cold = try await APIBenchmark.stream(target, APIBenchmark.body(target, [
                ["role": "system", "content": "[\(APIBenchmark.nonce())] \(system)\n\n# Repository context\n\(text)"],
                ["role": "user", "content": "Summarize what this code does in one sentence."]], maxTokens: readingAnswer))
            if let ttft = cold.ttft, let read = cold.promptTokens {
                reading["tokens"] = read
                reading["ttft_s"] = ttft
                reading["tps"] = Double(read) / ttft
            }
        }

        // Writing speed, over the middle of a code answer.
        try Task.checkCancellation()
        log("Writing…")
        let written = try await APIBenchmark.stream(target, APIBenchmark.body(target, [
            ["role": "system", "content": APIBenchmark.decodeSystem],
            ["role": "user", "content": "[run \(Double.random(in: 0..<1))] \(APIBenchmark.decodeUser)"]], maxTokens: 384))

        var results: [String: Any] = ["tasks": outcomes, "reading": reading, "usable_context": usable]
        if let rate = APIBenchmark.decodeRate(written) { results["writing_tps"] = rate }
        return ["results": results]
    }
}

/// An agent test's result file.
struct AgentResult: Identifiable, Hashable {
    let id: String
    let modelName: String
    var modelPath: String?
    let date: Date?
    let engine: String
    let tasks: [(name: String, outcome: AgentBenchmark.Outcome)]
    let readTokens: Int?
    let readingSpeed: Double?
    let writing: Double?
    let usable: Int
    /// Whether the tool calls are counted with Nearloop's mending, as apps get them with Repair Tool Calls on.
    let mending: Bool

    static func == (a: AgentResult, b: AgentResult) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    init?(file: URL, modelPath: String?, mending: Bool = Prefs.repairToolCalls) {
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["kind"] as? String == "nearloop-agent" else { return nil }
        let results = json["results"] as? [String: Any] ?? [:]
        let reading = results["reading"] as? [String: Any] ?? [:]
        id = file.path
        self.modelPath = modelPath
        modelName = (json["model"] as? [String: Any])?["name"] as? String ?? file.deletingPathExtension().lastPathComponent
        date = (json["time_utc"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        engine = json["engine"] as? String ?? "Kapitsa"
        tasks = (results["tasks"] as? [[String: Any]] ?? []).compactMap { task in
            guard let name = task["task"] as? String, let outcome = (task["outcome"] as? String).flatMap(AgentBenchmark.Outcome.init) else { return nil }
            return (name, outcome)
        }
        readTokens = reading["tokens"] as? Int
        readingSpeed = reading["tps"] as? Double
        writing = results["writing_tps"] as? Double
        usable = results["usable_context"] as? Int ?? 0
        self.mending = mending
    }

    var right: Int { tasks.filter { $0.outcome == .right }.count }
    var mended: Int { tasks.filter { $0.outcome == .mended }.count }
    var score: AgentScore {
        AgentScore(passed: right + (mending ? mended : 0), of: tasks.count,
                   readingSpeed: (readTokens ?? 0) >= AgentScore.readingCounts ? readingSpeed : nil, writing: writing, usable: usable)
    }
}

/// The agent-ready score: tool calls weigh 40, reading a 32K-token prompt, writing speed and the context that fits
/// in memory 20 each. Each part runs from nothing at what makes agent work impractical to full marks at what makes
/// it comfortable, on a log scale between (each doubling counts the same). Reading counts only when the whole 32K
/// prompt fitted, and a model that holds less than an agent's own prompt (16K) scores under 40 whatever else.
struct AgentScore: Equatable {
    /// Each part, 0 to 1.
    let tools: Double
    let reading: Double
    let writing: Double
    let context: Double
    /// Seconds to read 32K tokens at the measured speed.
    let readSeconds: Double?

    static let weights = (tools: 40.0, reading: 20.0, writing: 20.0, context: 20.0)
    /// Reading 32K tokens: comfortable within 20 s, impractical past 4 minutes.
    static let reading = (good: 20.0, bad: 240.0)
    /// Writing: comfortable from 50 tokens a second, impractical under 8.
    static let writingSpeed = (good: 50.0, bad: 8.0)
    /// Context in memory: comfortable from 64K tokens (an agent's prompt and a working conversation), impractical
    /// under 16K (less than most agents' own prompt and tools).
    static let contextTokens = (good: 65_536.0, bad: 16_384.0)
    /// A long-prompt read shorter than this (the context didn't hold 32K) doesn't stand for reading 32K.
    static let readingCounts = Int(Double(AgentBenchmark.readingTokens) * 0.9)
    /// The most a model scores when less than `contextTokens.bad` fits.
    static let cramped = 39
    let usable: Int

    init(passed: Int, of count: Int, readingSpeed: Double?, writing: Double?, usable: Int) {
        tools = count > 0 ? Double(passed) / Double(count) : 0
        readSeconds = readingSpeed.flatMap { $0 > 0 ? Double(AgentBenchmark.readingTokens) / $0 : nil }
        reading = readSeconds.map { Self.share(log: $0, good: Self.reading.good, bad: Self.reading.bad) } ?? 0
        self.writing = writing.map { Self.share(log: $0, good: Self.writingSpeed.good, bad: Self.writingSpeed.bad) } ?? 0
        context = Self.share(log: Double(usable), good: Self.contextTokens.good, bad: Self.contextTokens.bad)
        self.usable = usable
    }

    /// Where `value` sits between `bad` (0) and `good` (1) on a log scale; either may be the larger.
    static func share(log value: Double, good: Double, bad: Double) -> Double {
        guard value > 0 else { return 0 }
        return min(1, max(0, (Foundation.log(value) - Foundation.log(bad)) / (Foundation.log(good) - Foundation.log(bad))))
    }

    var total: Int {
        let sum = Int((tools * Self.weights.tools + reading * Self.weights.reading + writing * Self.weights.writing
                       + context * Self.weights.context).rounded())
        return Double(usable) < Self.contextTokens.bad ? min(sum, Self.cramped) : sum
    }

    /// Why the score is what it is, when one thing holds it down.
    var limit: String? {
        if Double(usable) < Self.contextTokens.bad {
            return "Only \(compactTokens(usable)) tokens of context fit: less than most coding agents’ own prompt and tools."
        }
        if readSeconds == nil { return "A 32K-token prompt didn’t fit, so reading counts nothing." }
        return nil
    }

    var grade: String {
        switch total {
        case 80...: return "Agent-ready"
        case 60..<80: return "Good for agents"
        case 40..<60: return "Limited"
        default: return "Not suited"
        }
    }
}
