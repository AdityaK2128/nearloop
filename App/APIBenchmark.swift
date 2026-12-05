import Foundation
import Darwin

/// The benchmark for models of an engine that has none of its own (Splash): Nearloop loads the model as it does for
/// a chat, then runs the tests of `kapitsa bench --quick` over the engine's OpenAI-compatible API, the way Kapitsa's
/// harness does (bench/harness/bench.py): a warm-up, three 512-token coding answers sampled at temperature 0.6 and
/// one greedy (generation speed, the median, over the middle of each answer), a cold prompt of about 4K tokens
/// (prefill speed and time to the first token) and a follow-up in that conversation, and a tool call. The long
/// prompt is source-like text Nearloop makes, the same every run, sized with the model's own tokenizer.
enum APIBenchmark {
    /// What a model needs to know of the server it talks to.
    struct Target {
        let base: URL
        let key: String
        let model: String
    }

    struct Answer {
        var ttft: Double?
        var total: Double = 0
        var content = ""
        var reasoning = ""
        var promptTokens: Int?
        var completionTokens: Int?
        var finish: String?
        /// Arrival time (seconds from the request) and characters of each streamed event that carried text.
        var events: [(Double, Int)] = []
        var toolCalls: [(name: String, arguments: String)] = []
    }

    struct Failure: LocalizedError { let errorDescription: String? }

    // The harness's prompts (bench.py), so the work asked of every engine is the same.
    static let decodeSystem = "You are a helpful coding assistant. Answer with code only."
    static let decodeUser = "Write a complete, well-commented Python module that implements an LRU cache with TTL expiry, a thread-safe wrapper, and a pytest test suite. Write at least 600 lines. Do not stop early."
    static let agentSystem = "You are Nace, a local coding agent. You help the user with their repository. Be precise. Use tools when you need to read files or run commands."
    static let followUp = "Now name one function defined in that file."
    static let tools: [[String: Any]] = [
        ["type": "function", "function": [
            "name": "read_file",
            "description": "Read a UTF-8 text file from the user's workspace and return its contents.",
            "parameters": ["type": "object", "properties": [
                "path": ["type": "string", "description": "Workspace-relative path"],
                "start_line": ["type": "integer", "description": "Optional first line (1-based)"]],
                "required": ["path"]]]],
        ["type": "function", "function": [
            "name": "run_shell",
            "description": "Run a shell command in the workspace and return stdout/stderr.",
            "parameters": ["type": "object", "properties": [
                "command": ["type": "string"], "timeout_s": ["type": "integer"]],
                "required": ["command"]]]],
    ]
    static let promptTokens = 4133
    static let answerTokens = 512

    /// Every sampling field explicit, so no engine falls back to a default of its own; thinking off, as the harness
    /// asks, in both the ways engines read it.
    static func body(_ target: Target, _ messages: [[String: Any]], maxTokens: Int, greedy: Bool = false,
                     extra: [String: Any] = [:]) -> [String: Any] {
        var body: [String: Any] = [
            "model": target.model, "messages": messages, "max_tokens": maxTokens, "stream": true,
            "stream_options": ["include_usage": true],
            "temperature": greedy ? 0.0 : 0.6, "top_p": greedy ? 1.0 : 0.95, "top_k": greedy ? 1 : 20, "min_p": 0.0,
            "presence_penalty": 0.0, "frequency_penalty": 0.0,
            "chat_template_kwargs": ["enable_thinking": false], "reasoning_effort": "none",
        ]
        for (key, value) in extra { body[key] = value }
        return body
    }

    /// One streamed chat completion, timed per event.
    static func stream(_ target: Target, _ body: [String: Any]) async throws -> Answer {
        var request = URLRequest(url: target.base.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 1800
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !target.key.isEmpty { request.setValue("Bearer \(target.key)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let started = Date()
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 400 { break } }
            throw Failure(errorDescription: "The server answered \(http.statusCode): \(text.prefix(300))")
        }
        var answer = Answer()
        var calls: [Int: (name: String, arguments: String)] = [:]
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if let usage = event["usage"] as? [String: Any] {
                answer.promptTokens = usage["prompt_tokens"] as? Int ?? answer.promptTokens
                answer.completionTokens = usage["completion_tokens"] as? Int ?? answer.completionTokens
            }
            guard let choice = (event["choices"] as? [[String: Any]])?.first else { continue }
            if let finish = choice["finish_reason"] as? String { answer.finish = finish }
            guard let delta = choice["delta"] as? [String: Any] else { continue }
            var characters = 0
            if let text = delta["content"] as? String { answer.content += text; characters += text.count }
            for key in ["reasoning_content", "reasoning"] {
                if let text = delta[key] as? String { answer.reasoning += text; characters += text.count }
            }
            for call in (delta["tool_calls"] as? [[String: Any]]) ?? [] {
                let index = call["index"] as? Int ?? 0
                let function = call["function"] as? [String: Any] ?? [:]
                var entry = calls[index] ?? ("", "")
                entry.name += function["name"] as? String ?? ""
                entry.arguments += function["arguments"] as? String ?? ""
                calls[index] = entry
                characters += max(1, (function["arguments"] as? String ?? "").count)
            }
            guard characters > 0 else { continue }
            let now = Date().timeIntervalSince(started)
            if answer.ttft == nil { answer.ttft = now }
            answer.events.append((now, characters))
        }
        answer.total = Date().timeIntervalSince(started)
        answer.toolCalls = calls.keys.sorted().compactMap { calls[$0] }
        return answer
    }

    /// The generation speed over the middle of an answer, as the harness measures it (bench.py `decode_rates`):
    /// from the event that completes token 16 to the last that ends 4 tokens before the end, with tokens shared
    /// among events by their characters when an event carries more than one. Nil when too few events came.
    static func decodeRate(_ answer: Answer) -> Double? {
        guard let tokens = answer.completionTokens ?? (answer.events.isEmpty ? nil : answer.events.count),
              tokens > 24, answer.events.count >= 2 else { return nil }
        let times = answer.events.map(\.0)
        var cumulative: [Double]
        if answer.events.count == tokens {
            cumulative = (1...tokens).map(Double.init)
        } else {
            let total = Double(answer.events.reduce(0) { $0 + $1.1 })
            guard total > 0 else { return nil }
            var sum = 0.0
            cumulative = answer.events.map { sum += Double($0.1); return sum * Double(tokens) / total }
        }
        guard let first = cumulative.firstIndex(where: { $0 >= 16 }),
              let last = cumulative.lastIndex(where: { $0 <= Double(tokens - 4) }),
              last > first, times[last] > times[first] else { return nil }
        return (cumulative[last] - cumulative[first]) / (times[last] - times[first])
    }

    /// Source-like text for the long prompt: the same every run, and about `tokens` long at `charactersPerToken`.
    static func repositoryText(tokens: Int, charactersPerToken: Double) -> String {
        let words = ["cache", "layer", "token", "buffer", "index", "state", "weight", "config", "attention", "router",
                     "expert", "block", "value", "key", "query", "scale", "offset", "stride", "batch", "sequence",
                     "window", "head", "norm", "residual", "output", "input", "mask", "position", "rotary", "page"]
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % bound
        }
        let target = Int(Double(tokens) * charactersPerToken)
        var text = "", length = 0, n = 0
        while length < target {
            n += 1
            let a = words[next(words.count)], b = words[next(words.count)], c = words[next(words.count)]
            let block = """
            def \(a)_\(b)_\(n)(\(c), \(b)_size=\(next(4096) + 1)):
                \"\"\"Return the \(c) \(a) of each \(b) in the \(words[next(words.count)]) \(words[next(words.count)]).\"\"\"
                \(a) = \(c).reshape(-1, \(b)_size)
                if \(a).shape[0] > \(next(512)):
                    \(a) = \(a)[: \(next(512) + 1)] * \(next(1000)) / 1000
                return \(a)


            """
            text += block
            length += block.utf8.count
        }
        return String(text.utf8.prefix(target)) ?? text
    }

    static func nonce() -> String { String(format: "session %012llx", UInt64.random(in: 0..<(1 << 48))) }

    static func median(_ values: [Double]) -> Double? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    /// Runs every test against a ready server and returns the result in the shape `BenchResult` reads.
    static func measure(_ target: Target, log: @escaping @Sendable (String) -> Void) async throws -> [String: Any] {
        var flags: [String] = [], invalid: [String] = []

        // Warm-up, which also tells how many characters the model's tokenizer puts in a token of such text.
        log("Warming up…")
        let sample = repositoryText(tokens: 600, charactersPerToken: 4)
        let warm = try await stream(target, body(target, [["role": "system", "content": "[\(nonce())] \(agentSystem)\n\n# Repository context\n\(sample)"],
                                                          ["role": "user", "content": "Say hi."]], maxTokens: 8))
        var perToken = 4.0
        if let used = warm.promptTokens, used > 200 { perToken = Double(sample.utf8.count) / Double(used - 60) }
        perToken = min(8, max(2, perToken))

        // Generation: three sampled answers and one greedy.
        var rates: [Double] = []
        for run in 1...3 {
            try Task.checkCancellation()
            log("Generation \(run) of 3…")
            let answer = try await stream(target, body(target, [["role": "system", "content": decodeSystem],
                                                                ["role": "user", "content": "[run \(Double.random(in: 0..<1))] \(decodeUser)"]],
                                                       maxTokens: answerTokens))
            if let rate = decodeRate(answer) { rates.append(rate) } else { invalid.append("decode: too few streamed tokens for a rate") }
            if answer.finish != "length" { flags.append("finish_reason=\(answer.finish ?? "none") (expected length)") }
        }
        try Task.checkCancellation()
        log("Greedy generation…")
        let greedy = try await stream(target, body(target, [["role": "system", "content": decodeSystem],
                                                            ["role": "user", "content": "[run \(Double.random(in: 0..<1))] \(decodeUser)"]],
                                                   maxTokens: answerTokens, greedy: true))

        // Prefill: a cold prompt of about 4K tokens, then a follow-up in the same conversation.
        try Task.checkCancellation()
        log("Reading a 4K-token prompt…")
        let context = repositoryText(tokens: promptTokens - 60, charactersPerToken: perToken)
        var messages: [[String: Any]] = [["role": "system", "content": "[\(nonce())] \(agentSystem)\n\n# Repository context\n\(context)"],
                                         ["role": "user", "content": "Summarize what this code does in two sentences."]]
        let cold = try await stream(target, body(target, messages, maxTokens: 64))
        messages += [["role": "assistant", "content": cold.content], ["role": "user", "content": followUp]]
        log("Follow-up…")
        let next = try await stream(target, body(target, messages, maxTokens: 64))
        var prefill: [String: Any] = ["target_tokens": promptTokens]
        if let ttft = cold.ttft {
            prefill["ttft_s"] = ttft
            if let tokens = cold.promptTokens { prefill["tokens"] = tokens; prefill["tps"] = Double(tokens) / ttft }
        } else { invalid.append("prefill: no token came") }
        if let ttft = next.ttft { prefill["followup_median_s"] = ttft }

        // Tool calling: the model should ask to read the file it was told to open.
        try Task.checkCancellation()
        log("Tool call…")
        let tool = try await stream(target, body(target, [["role": "system", "content": agentSystem],
                                                          ["role": "user", "content": "Open src/main.py and tell me what the entry point does."]],
                                                 maxTokens: 512, extra: ["tools": tools, "tool_choice": "auto"]))
        let toolsPass = tool.toolCalls.contains { call in
            guard call.name == "read_file",
                  let arguments = try? JSONSerialization.jsonObject(with: Data((call.arguments.isEmpty ? "{}" : call.arguments).utf8)) as? [String: Any],
                  let path = arguments["path"] as? String else { return false }
            return path.contains("main.py")
        }

        var decode: [String: Any] = ["runs": 3, "valid_runs": rates.count]
        if let rate = median(rates) { decode["median_tps"] = rate }
        var greedyResult: [String: Any] = [:]
        if let rate = decodeRate(greedy) { greedyResult["median_tps"] = rate }
        let results: [String: Any] = ["decode": decode, "decode_greedy": greedyResult, "prefill": [prefill],
                                      "tool_calls": toolsPass ? "pass" : "fail"]
        return ["results": results, "flags": Array(Set(flags)).sorted(), "invalid": Array(Set(invalid)).sorted()]
    }

    /// The physical footprint of a process and its children, in bytes: what Activity Monitor counts as its memory.
    static func footprint(of root: Int32) -> Int64 {
        let table = (try? Kapitsa.runSync("/bin/ps", ["-axo", "pid=,ppid="], timeout: 3))?.output ?? ""
        var children: [Int32: [Int32]] = [:]
        for row in table.split(separator: "\n") {
            let parts = row.split(separator: " ").compactMap { Int32($0) }
            if parts.count == 2 { children[parts[1], default: []].append(parts[0]) }
        }
        var total: Int64 = 0, stack = [root]
        while let pid = stack.popLast() {
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if status == 0 { total += Int64(info.ri_phys_footprint) }
            stack += children[pid] ?? []
        }
        return total
    }
}
