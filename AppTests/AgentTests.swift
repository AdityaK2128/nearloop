import Foundation

/// The agent test's grading (`AgentBenchmark.judge`) and its score (`AgentScore`).
enum AgentTests {
    /// A chat completion with these calls (arguments as written) and text.
    static func answer(_ calls: [(String, String)], text: String? = nil) -> Data {
        let toolCalls: [[String: Any]] = calls.enumerated().map { index, call in
            ["id": "call_\(index)", "type": "function", "function": ["name": call.0, "arguments": call.1]]
        }
        var message: [String: Any] = ["role": "assistant", "content": text.map { $0 as Any } ?? NSNull()]
        if !toolCalls.isEmpty { message["tool_calls"] = toolCalls }
        return try! JSONSerialization.data(withJSONObject: ["choices": [["index": 0, "message": message, "finish_reason": calls.isEmpty ? "stop" : "tool_calls"]]])
    }

    static func task(_ name: String) throws -> AgentBenchmark.ToolTask {
        guard let task = AgentBenchmark.tasks.first(where: { $0.name == name }) else { throw TestFailure(description: "no task \(name)") }
        return task
    }

    static let all: [Test] = [
        Test(name: "agent test: each task knows a right answer from a wrong one") {
            let right: [(String, Data)] = [
                ("Read a file", answer([("read_file", #"{"path": "src/app.py"}"#)])),
                ("Read from a line", answer([("read_file", #"{"path": "src/db.py", "start_line": 40}"#)])),
                ("Run a command", answer([("run_shell", #"{"command": "pytest -q"}"#)])),
                ("Search the code", answer([("search_code", #"{"pattern": "def parse_config"}"#)])),
                ("Search the code", answer([("run_shell", #"{"command": "grep -rn parse_config ."}"#)])),
                ("Write a file", answer([("write_file", #"{"path": "notes/todo.md", "content": "- fix the login bug\n"}"#)])),
                ("Edit a file", answer([("edit_file", #"{"path": "src/settings.py", "old_text": "DEBUG = True", "new_text": "DEBUG = False"}"#)])),
                ("Follow up on a result", answer([("edit_file", #"{"path": "config.json", "old_text": "\"debug\": false", "new_text": "\"debug\": true"}"#)])),
                ("Follow up on a result", answer([("write_file", #"{"path": "config.json", "content": "{\"debug\": true, \"port\": 8080}"}"#)])),
                ("List a folder", answer([("list_directory", #"{"path": "tests"}"#)])),
                ("Answer without a tool", answer([], text: "It means the server could not find the page: Not Found.")),
            ]
            for (name, data) in right {
                try expectEqual(AgentBenchmark.judge(try task(name), answer: data), .right, name)
            }
            let wrong: [(String, Data)] = [
                ("Read a file", answer([("run_shell", #"{"command": "cat src/app.py"}"#)])),
                ("Read a file", answer([], text: "I can't open files.")),
                ("Read from a line", answer([("read_file", #"{"path": "src/db.py"}"#)])),
                ("Edit a file", answer([("edit_file", #"{"path": "src/settings.py", "old_text": "DEBUG", "new_text": "DEBUG = False"}"#)])),
                ("Follow up on a result", answer([("read_file", #"{"path": "config.json"}"#)])),
                ("Follow up on a result", answer([("write_file", #"{"path": "config.json", "content": "{\"debug\": true}"}"#)])),
                ("Answer without a tool", answer([("search_code", #"{"pattern": "404"}"#)])),
            ]
            for (name, data) in wrong {
                try expectEqual(AgentBenchmark.judge(try task(name), answer: data), .wrong, name)
            }
        },

        Test(name: "agent test: a call right only once mended counts as mended") {
            try expectEqual(AgentBenchmark.judge(try task("Read from a line"), answer: answer([("read_file", #"{"path": "src/db.py", "start_line": "40"}"#)])),
                            .mended, "a quoted number")
            try expectEqual(AgentBenchmark.judge(try task("Read a file"), answer: answer([("Read_File", #"{"path": "src/app.py",}"#)])),
                            .mended, "a misspelled name and a trailing comma")
            try expectEqual(AgentBenchmark.judge(try task("Run a command"),
                                                 answer: answer([], text: #"<tool_call>{"name": "run_shell", "arguments": {"command": "pytest"}}</tool_call>"#)),
                            .mended, "written as text")
        },

        Test(name: "agent test: the score weighs each part, on a log scale between its limits") {
            let best = AgentScore(passed: 9, of: 9, readingSpeed: 32_768.0 / 20, writing: 50, usable: 65_536)
            try expectEqual(best.total, 100, "all at their good ends")
            try expectEqual(best.grade, "Agent-ready", "grade")
            let worst = AgentScore(passed: 0, of: 9, readingSpeed: 32_768.0 / 300, writing: 5, usable: 8_192)
            try expectEqual(worst.total, 0, "all past their bad ends")
            let cramped = AgentScore(passed: 9, of: 9, readingSpeed: 2_000, writing: 100, usable: 8_192)
            try expectEqual(cramped.total, AgentScore.cramped, "fast and accurate, but an agent's prompt doesn't fit")
            try expectEqual(cramped.grade, "Not suited", "grade")
            try expect(cramped.limit != nil, "and it says why")
            let middle = AgentScore(passed: 9, of: 9, readingSpeed: nil, writing: nil, usable: 32_768)
            try expectEqual(middle.context, 0.5, "32K is halfway from 16K to 64K")
            try expectEqual(middle.total, 50, "tools 40, context 10")
            try expect(middle.readSeconds == nil && middle.reading == 0, "nothing read: nothing for reading")
            let doubling = AgentScore.share(log: 20, good: 50, bad: 8) - AgentScore.share(log: 10, good: 50, bad: 8)
            let next = AgentScore.share(log: 40, good: 50, bad: 8) - AgentScore.share(log: 20, good: 50, bad: 8)
            try expect(abs(doubling - next) < 1e-9, "each doubling counts the same")
            try expectEqual(AgentScore.share(log: 10, good: 20, bad: 240), 1, "faster than good: full marks")
        },

        Test(name: "agent test: a result file reads back with its score") {
            let file = AppPaths.folder("benchmarks").appendingPathComponent("test-agent.json")
            defer { try? FileManager.default.removeItem(at: file) }
            let json: [String: Any] = ["kind": "nearloop-agent", "engine": "Kapitsa", "time_utc": "2026-12-06T10:00:00Z",
                                       "model": ["name": "Some-Model"],
                                       "results": ["tasks": [["task": "Read a file", "outcome": "right"], ["task": "Run a command", "outcome": "mended"],
                                                             ["task": "Edit a file", "outcome": "wrong"]],
                                                   "reading": ["tokens": 32_600, "tps": 1_600.0, "ttft_s": 20.0],
                                                   "writing_tps": 50.0, "usable_context": 65_536]]
            try JSONSerialization.data(withJSONObject: json).write(to: file)
            let mending = try unwrap(AgentResult(file: file, modelPath: nil, mending: true))
            try expectEqual(mending.modelName, "Some-Model", "name")
            try expectEqual(mending.right + mending.mended, 2, "right with mending")
            let without = try unwrap(AgentResult(file: file, modelPath: nil, mending: false))
            try expect(without.score.total < mending.score.total, "mended calls count only with Repair Tool Calls on")
            try expect(BenchResult(file: file, modelPath: nil) == nil, "not read as a speed benchmark")
            try expect(mending.score.readSeconds != nil, "a whole 32K read counts")
        },
    ]

    static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw TestFailure(description: "nothing there") }
        return value
    }
}
