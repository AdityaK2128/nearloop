import Foundation

/// Mending tool calls a model got slightly wrong (`ToolRepair`), and doing it to answers on their way through the
/// gateway (`ToolCallMender`), for each API, streamed and not, however the engine's bytes are cut.
enum ToolRepairTests {
    static let schema: [String: Any] = ["type": "object", "properties": [
        "path": ["type": "string"], "limit": ["type": "integer"], "ratio": ["type": "number"], "force": ["type": "boolean"],
        "options": ["type": "object"], "files": ["type": "array"], "note": ["type": "string"], "mode": ["type": ["string", "null"]],
    ], "required": ["path"]]
    static let toolbox = ToolRepair.Toolbox(schemas: ["read_file": schema, "write_file": ["type": "object", "properties": ["path": ["type": "string"]]]])
    static let tools: [[String: Any]] = [["type": "function", "function": ["name": "read_file", "parameters": schema]]]

    static func parsed(_ text: String) throws -> JSONFields {
        guard let (object, _) = ToolRepair.parseObject(text) else { throw TestFailure(description: "couldn’t read \(text)") }
        return object
    }

    /// Whether two values mean the same, whatever the order of their fields.
    static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = (a as? JSONFields)?.json.value ?? a, let b else { return a == nil && b == nil }
        return (a as AnyObject).isEqual(b)
    }

    // MARK: Answers as an engine sends them, and as the app reads them

    static func jsonAnswer(_ object: [String: Any], status: Int = 200) -> Data {
        jsonAnswer(try! JSONSerialization.data(withJSONObject: object), status: status)
    }

    static func jsonAnswer(_ body: Data, status: Int = 200) -> Data {
        var data = Data("HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        data.append(body)
        return data
    }

    /// An event stream, chunked as Kapitsa sends it (`chunked`), with several events in one chunk.
    static func streamAnswer(_ events: [String], chunked: Bool = true) -> Data {
        var data = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\(chunked ? "Transfer-Encoding: chunked\r\n" : "")Connection: close\r\n\r\n".utf8)
        guard chunked else { data.append(Data(events.joined().utf8)); return data }
        var index = 0
        while index < events.count {
            let piece = events[index..<min(events.count, index + 2)].joined()
            data.append(Data((String(piece.utf8.count, radix: 16) + "\r\n" + piece + "\r\n").utf8))
            index += 2
        }
        data.append(Data("0\r\n\r\n".utf8))
        return data
    }

    static func event(_ object: [String: Any], named: Bool = false) -> String {
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        return (named ? "event: \(object["type"] as? String ?? "")\n" : "") + "data: \(json)\n\n"
    }

    /// Feeds the answer to the mender `size` bytes at a time; what the app gets.
    static func run(_ mender: ToolCallMender, _ answer: Data, size: Int) -> Data {
        var out = Data(), offset = 0
        while offset < answer.count {
            out.append(mender.feed(answer.subdata(in: offset..<min(answer.count, offset + size))))
            offset += size
        }
        out.append(mender.finish())
        return out
    }

    /// The head and the body without its chunked framing; throws when the framing is wrong.
    static func read(_ answer: Data) throws -> (head: String, body: Data) {
        guard let end = answer.range(of: Data("\r\n\r\n".utf8)) else { throw TestFailure(description: "no head") }
        let head = String(decoding: answer[..<end.lowerBound], as: UTF8.self)
        var rest = Data(answer[end.upperBound...])
        if let length = head.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") }) {
            try expectEqual(Int(length.dropFirst(15).trimmingCharacters(in: .whitespaces)), rest.count, "Content-Length")
        }
        guard head.lowercased().contains("transfer-encoding: chunked") else { return (head, rest) }
        var body = Data()
        while true {
            guard let line = rest.range(of: Data("\r\n".utf8)), let size = Int(String(decoding: rest[rest.startIndex..<line.lowerBound], as: UTF8.self), radix: 16) else {
                throw TestFailure(description: "bad chunk at: \(String(decoding: rest.prefix(40), as: UTF8.self))")
            }
            rest = Data(rest[line.upperBound...])
            if size == 0 {
                try expectEqual(String(decoding: rest, as: UTF8.self), "\r\n", "the stream ends")
                return (head, body)
            }
            try expect(rest.count >= size + 2, "a whole chunk")
            body.append(rest.prefix(size))
            try expectEqual(String(decoding: rest[rest.startIndex + size..<rest.startIndex + size + 2], as: UTF8.self), "\r\n", "chunk end")
            rest = Data(rest.dropFirst(size + 2))
        }
    }

    /// Each event's name and data, with "[DONE]" as a data of its own.
    static func events(_ body: Data) throws -> [(name: String?, data: Any)] {
        try String(decoding: body, as: UTF8.self).components(separatedBy: "\n\n").filter { !$0.isEmpty }.map { text in
            var name: String?, data = ""
            for line in text.components(separatedBy: "\n") {
                if line.hasPrefix("event: ") { name = String(line.dropFirst(7)) }
                if line.hasPrefix("data: ") { data = String(line.dropFirst(6)) }
            }
            if data == "[DONE]" { return (name, data) }
            return (name, try json(Data(data.utf8)))
        }
    }

    /// The text and tool calls a chat stream adds up to, as Nearloop's own chat puts them together.
    static func chatStream(_ body: Data) throws -> (text: String, calls: [ChatToolCall], finish: [String], done: Bool) {
        var text = "", calls: [Int: ChatToolCall] = [:], finish: [String] = [], done = false
        for (_, data) in try events(body) {
            if data as? String == "[DONE]" { done = true; continue }
            try expect(!done, "nothing after [DONE]")
            for choice in (data as? [String: Any])?["choices"] as? [[String: Any]] ?? [] {
                let delta = choice["delta"] as? [String: Any] ?? [:]
                text += delta["content"] as? String ?? ""
                ChatToolCall.add(delta["tool_calls"] as? [[String: Any]] ?? [], to: &calls)
                if let reason = choice["finish_reason"] as? String { finish.append(reason) }
            }
        }
        return (text, calls.keys.sorted().map { calls[$0]! }, finish, done)
    }

    static func chatChunk(_ delta: [String: Any], finish: String? = nil) -> String {
        event(["id": "chatcmpl-1", "object": "chat.completion.chunk", "created": 1, "model": "local",
               "choices": [["index": 0, "delta": delta, "finish_reason": finish.map { $0 as Any } ?? NSNull()]]])
    }

    static let all: [Test] = [
        Test(name: "tool repair: arguments that aren't quite JSON are read") {
            let cases: [(String, [String: Any])] = [
                (#"{"path": "a.txt"} and then some words"#, ["path": "a.txt"]),
                ("```json\n{\"path\": \"a.txt\"}\n```", ["path": "a.txt"]),
                (#"{"path": "a.txt""#, ["path": "a.txt"]),
                (#"{"path": "a.txt", "options": {"x": [1, 2"#, ["path": "a.txt", "options": ["x": [1, 2]]]),
                (#"{"path": "a.txt", "files": ["b", "c",],}"#, ["path": "a.txt", "files": ["b", "c"]]),
                (#"{"path": "a.txt", "force": True, "mode": None}"#, ["path": "a.txt", "force": true, "mode": NSNull()]),
                ("{'path': 'a.txt', 'note': 'x'}", ["path": "a.txt", "note": "x"]),
                (#""{\"path\": \"a.txt\"}""#, ["path": "a.txt"]),
                (#"{"path": "a.txt", "limit":"#, ["path": "a.txt"]),
                (#"{"path": "a.txt", "note": "a } and a ] inside, \"quoted\""#, ["path": "a.txt", "note": #"a } and a ] inside, "quoted""#]),
                (#"{"note": "True stays True, it's text", "force": False}"#, ["note": "True stays True, it's text", "force": false]),
            ]
            for (text, expected) in cases {
                guard let (object, mended) = ToolRepair.parseObject(text) else { throw TestFailure(description: "couldn’t read \(text)") }
                try expect(same(object, expected), "\(text) read as \(object)")
                try expect(mended, "\(text) counts as mended")
            }
            let right = try expectRead(#"{"path": "it's fine", "n": 1}"#)
            try expect(!right.mended, "valid JSON isn’t counted")
            for text in ["not json", "", "[1, 2]", "{\"a\" 1 2 3"] {
                try expect(ToolRepair.parseObject(text) == nil, "\(text) isn’t an object")
            }
        },

        Test(name: "tool repair: arguments are matched to the tool's schema") {
            let (object, fixes) = ToolRepair.mend(object: JSONFields([
                "path": "a.txt", "limit": "20", "ratio": "0.5", "force": "TRUE", "options": #"{"x": 1}"#,
                "files": #"["a", "b"]"#, "note": "42", "mode": "fast",
            ]), schema: schema)
            try expect(same(object, ["path": "a.txt", "limit": 20, "ratio": 0.5, "force": true, "options": ["x": 1],
                                     "files": ["a", "b"], "note": "42", "mode": "fast"]), "mended: \(object)")
            try expectEqual(fixes, [.quoted, .nested], "fixes")
            let (unsure, none) = ToolRepair.mend(object: JSONFields(["path": "a", "limit": "twenty", "options": "x"]), schema: schema)
            try expect(same(unsure, ["path": "a", "limit": "twenty", "options": "x"]) && none.isEmpty, "what can’t be read stays: \(unsure)")
            let (unwrapped, wrapped) = ToolRepair.mend(object: JSONFields(["name": "read_file", "arguments": ["path": "a", "limit": 3]]), schema: schema)
            try expect(same(unwrapped, ["path": "a", "limit": 3]), "the call inside its arguments: \(unwrapped)")
            try expectEqual(wrapped, [.wrapped], "fix")
            let takesArguments: [String: Any] = ["type": "object", "properties": ["name": ["type": "string"], "arguments": ["type": "object"]]]
            let (kept, _) = ToolRepair.mend(object: JSONFields(["name": "x", "arguments": ["a": 1]]), schema: takesArguments)
            try expect(same(kept, ["name": "x", "arguments": ["a": 1]]), "a tool that takes those keys keeps them")
        },

        Test(name: "tool repair: a tool's name is matched despite case, separators or a prefix") {
            let box = ToolRepair.Toolbox(schemas: ["read_file": [:], "write_file": [:], "Bash": [:]])
            for (called, expected) in [("read_file", "read_file"), ("Read_File", "read_file"), ("readFile", "read_file"),
                                       ("read-file", "read_file"), ("functions.read_file", "read_file"), ("bash", "Bash")] {
                try expectEqual(box.name(for: called), expected, called)
            }
            try expect(box.name(for: "delete_file") == nil, "a tool not offered")
            let twins = ToolRepair.Toolbox(schemas: ["read_file": [:], "readfile": [:]])
            try expect(twins.name(for: "READFILE") == nil, "two that could be meant: neither")
            try expectEqual(twins.name(for: "readfile"), "readfile", "the exact one")
            let request: [String: Any] = ["tools": [
                ["type": "function", "function": ["name": "chat_tool", "parameters": ["type": "object"]]],
                ["type": "function", "name": "responses_tool", "parameters": ["type": "object"]],
                ["name": "anthropic_tool", "input_schema": ["type": "object"]],
            ]]
            try expectEqual(Set(ToolRepair.Toolbox(request: request).schemas.keys), ["chat_tool", "responses_tool", "anthropic_tool"], "each API's tools")
        },

        Test(name: "tool repair: calls written into text are found, wherever the pieces break") {
            let text = "Let me look. <tool_call>\n{\"name\": \"read_file\", \"arguments\": {\"path\": \"a.txt\"}}\n</tool_call>"
            var watch = WrittenCalls()
            watch.known = { $0 == "read_file" }
            var passed = "", calls: [WrittenCalls.Call] = []
            for character in text {
                let (out, found) = watch.take(String(character))
                passed += out
                calls += found
            }
            let (rest, more) = watch.close()
            try expectEqual(passed + rest, "Let me look. ", "the text")
            try expectEqual((calls + more).map(\.name), ["read_file"], "the call")
            try expect(same((calls + more).first?.arguments, ["path": "a.txt"]), "its arguments")

            var plain = WrittenCalls()
            plain.known = { $0 == "read_file" }
            var out = ""
            for piece in ["if a < b and <tool", "ing> is <tool_call", "> not a call"] { out += plain.take(piece).text }
            out += plain.close().text
            try expectEqual(out, "if a < b and <tooling> is <tool_call> not a call", "text that only looks like one")

            var unknown = WrittenCalls()
            unknown.known = { $0 == "read_file" }
            let other = "<tool_call>{\"name\": \"rm_rf\", \"arguments\": {}}</tool_call>"
            let taken = unknown.take(other)
            try expectEqual(taken.text, other, "a tool not offered stays text")
            try expect(taken.calls.isEmpty, "and isn’t a call")

            let xml = WrittenCalls.read("<tool_call>\n<function=read_file>\n<parameter=path>\na b.txt\n</parameter>\n<parameter=limit>\n20\n</parameter>\n</function>\n</tool_call>")
            try expectEqual(xml?.name, "read_file", "XML form")
            try expect(same(xml?.arguments, ["path": "a b.txt", "limit": 20]), "its arguments: \(String(describing: xml?.arguments))")
            var cut = WrittenCalls()
            cut.known = { $0 == "read_file" }
            _ = cut.take("<tool_call>{\"name\": \"read_file\", \"arguments\": {\"path\": \"a")
            let closed = cut.close()
            try expect(closed.text.isEmpty && closed.calls.count == 1, "a call cut off at the end is still read")
        },

        Test(name: "tool repair: the forms models fall back to are read, as Qwen 4 writes follow-up calls") {
            // The forms seen in one agent's broken follow-up calls (oMLX issue 5972), each streamed in small pieces.
            let disable: [String: Any] = ["action": "disable", "job_id": "JOB_ID_HERE"]
            let forms: [(String, String, [[String: Any]])] = [
                ("invoke", "<tool_call>function_calls><invoke name=\"cron\"><parameter name=\"action\">disable</parameter>\n<parameter name=\"job_id\">JOB_ID_HERE</parameter>\n</invoke></function_calls>", [disable]),
                ("function name", "<tool_call>function_calls><function name=\"cron\"><parameter name=\"action\">disable</parameter><parameter name=\"job_id\">JOB_ID_HERE</parameter></function></function_calls>", [disable]),
                ("tag and parameter=", "<tool_call>function_calls><cron><parameter=action>disable</parameter><parameter=job_id>JOB_ID_HERE</parameter></cron></function_calls>", [disable]),
                ("tag and child tags", "<tool_call>function_calls><cron><action>disable</action><job_id>JOB_ID_HERE</job_id></cron></function_calls>", [disable]),
                ("name>json", "<tool_call>function_calls>cron>{\"action\": \"disable\", \"job_id\": \"JOB_ID_HERE\"}</function_calls>", [disable]),
                ("json", "<tool_call>function_calls>{\"name\": \"cron\", \"arguments\": {\"action\": \"disable\", \"job_id\": \"JOB_ID_HERE\"}}</function_calls>", [disable]),
                ("function_name", "<tool_call>function_calls><function_name>cron</function_name><parameters>{\"action\": \"disable\", \"job_id\": \"JOB_ID_HERE\"}</parameters></function_calls>", [disable]),
                ("function_results", "<tool_call>function_results><invoke name=\"cron\"><parameter name=\"action\">disable</parameter><parameter name=\"job_id\">JOB_ID_HERE</parameter></invoke></function_results>", [disable]),
                ("lost <", "<tool_call>function=cron>\n<parameter=action>\ndisable\n</parameter>\n<parameter=job_id>\nJOB_ID_HERE\n</parameter>\n</function>\n</tool_call>", [disable]),
                ("two at once", "<function_calls><invoke name=\"exec\"><parameter name=\"command\">ls -la</parameter></invoke><invoke name=\"cron\"><parameter name=\"action\">disable</parameter><parameter name=\"job_id\">JOB_ID_HERE</parameter></invoke></function_calls>", [["command": "ls -la"], disable]),
            ]
            for (what, written, expected) in forms {
                for size in [1, 4, 1000] {
                    var watch = WrittenCalls()
                    watch.known = { ["cron", "exec"].contains($0) }
                    var text = "", calls: [WrittenCalls.Call] = []
                    // Inside "<tool_call>", the model may still close it after the call ended another way.
                    let after = written.hasPrefix("<tool_call>") ? "</tool_call>Done." : "Done."
                    let all = "Disabling it. " + written + after
                    var rest = Substring(all)
                    while !rest.isEmpty {
                        let taken = watch.take(String(rest.prefix(size)))
                        text += taken.text; calls += taken.calls
                        rest = rest.dropFirst(size)
                    }
                    let closed = watch.close()
                    text += closed.text; calls += closed.calls
                    try expectEqual(calls.count, expected.count, "\(what), pieces of \(size): \(text)")
                    for (call, arguments) in zip(calls, expected) {
                        try expect(same(call.arguments, arguments), "\(what) (\(call.name)): \(call.arguments)")
                    }
                    // A "</tool_call>" left after a call that ended another way isn't shown.
                    let tail = written.hasPrefix("<tool_call>") && written.hasSuffix("</tool_call>") ? "</tool_call>Done." : "Done."
                    try expectEqual(text, "Disabling it. " + tail, "\(what), pieces of \(size): the text around it")
                }
            }

            var unknown = WrittenCalls()
            unknown.known = { $0 == "exec" }
            let other = "<function_calls><invoke name=\"exec\"><parameter name=\"command\">ls</parameter></invoke><invoke name=\"rm_rf\"></invoke></function_calls>"
            let taken = unknown.take(other)
            try expectEqual(taken.text, other, "one tool not offered: all of it stays text")
            try expect(taken.calls.isEmpty, "and none of it is a call")
            var prose = WrittenCalls()
            prose.known = { _ in true }
            var out = prose.take("Use <b>bold</b> and x > 1. ").text
            out += prose.close().text
            try expectEqual(out, "Use <b>bold</b> and x > 1. ", "markup that isn't a call passes")

            // In a chat answer: the call becomes one, and the answer finishes as a tool call.
            let toolboxWithCron = ToolRepair.Toolbox(schemas: ["cron": ["type": "object", "properties": ["action": ["type": "string"], "job_id": ["type": "string"]]]])
            let stream = streamAnswer([
                chatChunk(["role": "assistant", "content": ""]),
                chatChunk(["content": "<tool_call>function_calls><invoke name=\"cron\"><parameter name=\"action\">disable</parameter>"]),
                chatChunk(["content": "<parameter name=\"job_id\">JOB_ID_HERE</parameter></invoke></function_calls>"]),
                chatChunk([:], finish: "stop"), "data: [DONE]\n\n",
            ])
            let mender = ToolCallMender(api: .chat, toolbox: toolboxWithCron)
            let (text, calls, finish, _) = try chatStream(read(run(mender, stream, size: 7)).body)
            try expectEqual(text, "", "no text left")
            try expectEqual(calls.map(\.name), ["cron"], "the call")
            try expect(same(try parsed(calls.first?.arguments ?? ""), disable), "arguments: \(calls)")
            try expectEqual(finish, ["tool_calls"], "finish")
        },

        Test(name: "tool repair: a whole chat answer gets its calls mended, with a new length") {
            let answer = jsonAnswer(["id": "1", "object": "chat.completion", "choices": [["index": 0, "finish_reason": "tool_calls", "message": [
                "role": "assistant", "content": NSNull(),
                "tool_calls": [["id": "call_1", "type": "function", "function": ["name": "Read_File", "arguments": #"{"path": "a.txt", "limit": "20""#]]],
            ]]]])
            let mender = ToolCallMender(api: .chat, toolbox: toolbox)
            let (head, body) = try read(run(mender, answer, size: 7))
            try expect(head.hasPrefix("HTTP/1.1 200"), "status kept")
            let call = try first(((json(body)["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? [])
            let function = call["function"] as? [String: Any] ?? [:]
            try expectEqual(function["name"] as? String, "read_file", "name")
            try expect(same(try parsed(function["arguments"] as? String ?? ""), ["path": "a.txt", "limit": 20]), "arguments: \(function)")
            try expectEqual(mender.report, ToolCallMender.Report(calls: 1, mended: 1, failed: 0, fixes: [.json: 1, .quoted: 1, .name: 1]), "report")
        },

        Test(name: "tool repair: right answers pass unchanged") {
            let right = jsonAnswer(["choices": [["index": 0, "message": ["role": "assistant", "content": NSNull(), "tool_calls": [
                ["id": "c", "type": "function", "function": ["name": "read_file", "arguments": #"{"path":"a.txt"}"#]]]]]]])
            let mender = ToolCallMender(api: .chat, toolbox: toolbox)
            try expectEqual(run(mender, right, size: 5), right, "a whole answer, byte for byte")
            try expectEqual(mender.report, ToolCallMender.Report(calls: 1), "counted, not mended")

            let error = jsonAnswer(["error": ["message": "context too long"]], status: 400)
            try expectEqual(run(ToolCallMender(api: .chat, toolbox: toolbox), error, size: 3), error, "an error")
            let text = Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhello <tool_call>".utf8)
            try expectEqual(run(ToolCallMender(api: .chat, toolbox: toolbox), text, size: 4), text, "another kind")

            let stream = streamAnswer([chatChunk(["role": "assistant", "content": ""]), chatChunk(["content": "Hello"]),
                                       chatChunk(["content": " there, a < b."]), chatChunk([:], finish: "stop"), "data: [DONE]\n\n"])
            let out = try read(run(ToolCallMender(api: .chat, toolbox: toolbox), stream, size: 1)).body
            try expectEqual(String(decoding: out, as: UTF8.self), String(decoding: try read(stream).body, as: UTF8.self), "a stream with no calls")
            try expect(ToolCallMender(path: "/v1/chat/completions", body: Data(#"{"messages":[]}"#.utf8)) == nil, "no tools offered: nothing to mend")
            try expect(ToolCallMender(path: "/v1/embeddings", body: Data(#"{"tools":[{"name":"x"}]}"#.utf8)) == nil, "another API")
        },

        Test(name: "tool repair: a streamed chat call is held until whole, then sent mended") {
            let stream = streamAnswer([
                chatChunk(["role": "assistant", "content": ""]), chatChunk(["content": "Reading it."]),
                chatChunk(["tool_calls": [["index": 0, "id": "call_9", "type": "function", "function": ["name": "read_file", "arguments": #"{"path": "a.t"#]]]]),
                chatChunk(["tool_calls": [["index": 0, "function": ["arguments": #"xt", "limit": "5",}"#]]]]),
                chatChunk([:], finish: "tool_calls"),
                event(["id": "chatcmpl-1", "object": "chat.completion.chunk", "choices": [], "usage": ["prompt_tokens": 10, "completion_tokens": 5]]),
                "data: [DONE]\n\n",
            ])
            for size in [1, 13, 4096] {
                let mender = ToolCallMender(api: .chat, toolbox: toolbox)
                let (text, calls, finish, done) = try chatStream(read(run(mender, stream, size: size)).body)
                try expectEqual(text, "Reading it.", "text, \(size)-byte pieces")
                try expectEqual(calls.map(\.name), ["read_file"], "one call")
                try expectEqual(calls.first?.id, "call_9", "its id")
                try expect(same(try parsed(calls.first?.arguments ?? ""), ["path": "a.txt", "limit": 5]), "arguments: \(calls)")
                try expect(ToolRepair.parseObject(calls.first?.arguments ?? "")?.mended == false, "sent as valid JSON")
                try expectEqual(finish, ["tool_calls"], "finish")
                try expect(done, "[DONE] still last")
                try expectEqual(mender.report.fixes, [.json: 1, .quoted: 1], "fixes")
            }
        },

        Test(name: "tool repair: a call written into a chat answer's text becomes a call") {
            let stream = streamAnswer([
                chatChunk(["role": "assistant", "content": ""]), chatChunk(["content": "I'll read it. <tool"]),
                chatChunk(["content": #"_call>{"name": "read_file", "arguments": {"path": "a.txt"}}"#]),
                chatChunk(["content": "</tool_call>"]), chatChunk([:], finish: "stop"), "data: [DONE]\n\n",
            ])
            let mender = ToolCallMender(api: .chat, toolbox: toolbox)
            let (text, calls, finish, done) = try chatStream(read(run(mender, stream, size: 9)).body)
            try expectEqual(text, "I'll read it. ", "the text")
            try expectEqual(calls.map(\.name), ["read_file"], "the call")
            try expect(calls.first?.id.hasPrefix("call_") == true, "with an id")
            try expect(same(try parsed(calls.first?.arguments ?? ""), ["path": "a.txt"]), "arguments")
            try expectEqual(finish, ["tool_calls"], "finish")
            try expect(done, "done")
            try expectEqual(mender.report.fixes, [.written: 1], "fix")

            let whole = jsonAnswer(["choices": [["index": 0, "finish_reason": "stop", "message": ["role": "assistant",
                "content": "<function=read_file>\n<parameter=path>\na.txt\n</parameter>\n</function>"]]]])
            let message = (try json(read(run(ToolCallMender(api: .chat, toolbox: toolbox), whole, size: 64)).body)["choices"] as? [[String: Any]])?.first
            let call = try first((message?["message"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? [])
            try expectEqual((call["function"] as? [String: Any])?["name"] as? String, "read_file", "whole answer, XML form")
            try expect((message?["message"] as? [String: Any])?["content"] is NSNull, "no text left")
            try expectEqual(message?["finish_reason"] as? String, "tool_calls", "finish")
        },

        Test(name: "tool repair: Anthropic tool input is mended, streamed and not") {
            let stream = streamAnswer([
                event(["type": "message_start", "message": ["id": "msg_1", "role": "assistant", "content": []]], named: true),
                event(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]], named: true),
                event(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Reading."]], named: true),
                event(["type": "content_block_stop", "index": 0], named: true),
                event(["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "toolu_1", "name": "Read_File", "input": [:]]], named: true),
                event(["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": #"{"path": "a.txt", "#]], named: true),
                event(["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": #""limit": "5",}"#]], named: true),
                event(["type": "content_block_stop", "index": 1], named: true),
                event(["type": "message_delta", "delta": ["stop_reason": "tool_use"]], named: true),
                event(["type": "message_stop"], named: true),
            ])
            let mender = ToolCallMender(api: .messages, toolbox: toolbox)
            let out = try events(read(run(mender, stream, size: 11)).body)
            try expect(out.allSatisfy { $0.name == ($0.data as? [String: Any])?["type"] as? String }, "each event named by its type")
            let types = out.map { ($0.data as? [String: Any])?["type"] as? String ?? "" }
            try expectEqual(types, ["message_start", "content_block_start", "content_block_delta", "content_block_stop", "content_block_start",
                                    "content_block_delta", "content_block_stop", "message_delta", "message_stop"], "events")
            let start = out[4].data as? [String: Any]
            try expectEqual((start?["content_block"] as? [String: Any])?["name"] as? String, "read_file", "name")
            let delta = (out[5].data as? [String: Any])?["delta"] as? [String: Any]
            try expect(same(try parsed(delta?["partial_json"] as? String ?? ""), ["path": "a.txt", "limit": 5]), "input: \(String(describing: delta))")
            try expectEqual(mender.report, ToolCallMender.Report(calls: 1, mended: 1, failed: 0, fixes: [.json: 1, .quoted: 1, .name: 1]), "report")

            let whole = jsonAnswer(["id": "msg_2", "type": "message", "role": "assistant", "stop_reason": "tool_use", "content": [
                ["type": "text", "text": "Reading."],
                ["type": "tool_use", "id": "toolu_2", "name": "read_file", "input": ["path": "a.txt", "force": "true"]],
                ["type": "tool_use", "id": "toolu_3", "name": "read_file", "input": #"{"path": "b.txt"}"#],
            ]])
            let wholeMender = ToolCallMender(api: .messages, toolbox: toolbox)
            let content = try json(read(run(wholeMender, whole, size: 100)).body)["content"] as? [[String: Any]] ?? []
            try expect(same(content[1]["input"], ["path": "a.txt", "force": true]), "a quoted boolean: \(content)")
            try expect(same(content[2]["input"], ["path": "b.txt"]), "input sent as text")
            try expectEqual(wholeMender.report.fixes, [.quoted: 1, .shape: 1], "fixes")
        },

        Test(name: "tool repair: what was right in a call stays as the model wrote it") {
            // The order of the fields, nested ones too, and the model's own digits.
            let written = #"{"path": "a.txt", "options": {"z": 1, "a": {"y": 0.10, "b": [1, 2]}}, "limit": "20", "ratio": "0.10", "force": true}"#
            let mended = #"{"path":"a.txt","options":{"z": 1, "a": {"y": 0.10, "b": [1, 2]}},"limit":20,"ratio":0.10,"force":true}"#
            var stream = streamAnswer([
                chatChunk(["tool_calls": [["index": 0, "id": "call_1", "type": "function", "function": ["name": "read_file", "arguments": written]]]]),
                chatChunk([:], finish: "tool_calls"), "data: [DONE]\n\n",
            ])
            try expectEqual(try chatStream(read(run(ToolCallMender(api: .chat, toolbox: toolbox), stream, size: 40)).body).calls.first?.arguments, mended, "chat")

            stream = streamAnswer([
                chatChunk(["content": "<function=read_file>\n<parameter=path>\na.txt\n</parameter>\n<parameter=options>\n{\"z\": 1, \"a\": 0.10}\n</parameter>\n<parameter=limit>20</parameter>\n</function>"]),
                chatChunk([:], finish: "stop"), "data: [DONE]\n\n",
            ])
            try expectEqual(try chatStream(read(run(ToolCallMender(api: .chat, toolbox: toolbox), stream, size: 40)).body).calls.first?.arguments,
                            #"{"path":"a.txt","options":{"z": 1, "a": 0.10},"limit":20}"#, "a call written as text")

            // Anthropic's whole answer has the input as an object, and the calls beside it stay too.
            let whole = #"{"id":"msg_1","content":[{"type":"text","text":"Reading."},{"type":"tool_use","id":"t1","name":"read_file","input":\#(written)},{"type":"tool_use","id":"t2","name":"read_file","input":{"path":"b.txt","note":"0.10","mode":"fast"}}],"usage":{"input_tokens":1}}"#
            let out = try read(run(ToolCallMender(api: .messages, toolbox: toolbox), jsonAnswer(Data(whole.utf8)), size: 50)).body
            try expectEqual(String(decoding: out, as: UTF8.self), whole.replacingOccurrences(of: written, with: mended), "Anthropic, whole")

            let start = #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"read_file","input":\#(written)}}"# + "\n\n"
            stream = streamAnswer([start, event(["type": "content_block_stop", "index": 0]), event(["type": "message_stop"])])
            let sent = try events(read(run(ToolCallMender(api: .messages, toolbox: toolbox), stream, size: 50)).body)
            let delta = (sent[1].data as? [String: Any])?["delta"] as? [String: Any]
            try expectEqual(delta?["partial_json"] as? String, mended, "Anthropic, streamed with its input at the start")
        },

        Test(name: "tool repair: a call written as text gives a tool its text, even when that reads as JSON") {
            let schema: [String: Any] = ["type": "object", "properties": ["path": ["type": "string"], "content": ["type": "string"], "mode": ["type": ["integer", "string"]], "data": ["type": "object"]]]
            let box = ToolRepair.Toolbox(schemas: ["write": schema])
            func arguments(_ text: String) throws -> String? {
                let stream = streamAnswer([chatChunk(["content": text]), chatChunk([:], finish: "stop"), "data: [DONE]\n\n"])
                return try chatStream(read(run(ToolCallMender(api: .chat, toolbox: box), stream, size: 30)).body).calls.first?.arguments
            }
            let file = "{\n  \"name\": \"x\",\n  \"list\": [1, 2,],\n}"
            let call = try json(Data((arguments("<function=write>\n<parameter=path>\n42\n</parameter>\n<parameter=content>\n\(file)\n</parameter>\n<parameter=mode>\n7\n</parameter>\n<parameter=data>\n{\"a\": [1,]}\n</parameter>\n</function>") ?? "").utf8))
            try expectEqual(call["content"] as? String, file, "a file's content, trailing commas and all")
            try expectEqual(call["path"] as? String, "42", "a name made of digits")
            try expectEqual(call["mode"] as? Int, 7, "a number where the tool takes one")
            try expect(same(call["data"], ["a": [1]]), "an object where the tool takes one: \(call)")
            try expectEqual(try arguments(#"<tool_call>{"name": "write", "arguments": {"path": "a.json", "content": {"b": 1, "a": 0.10}}}</tool_call>"#),
                            #"{"path":"a.json","content":"{\"b\": 1, \"a\": 0.10}"}"#, "the JSON form")
        },

        Test(name: "tool repair: Responses API calls are mended once, wherever they appear") {
            let item: [String: Any] = ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "read_file", "arguments": #"{"path": "a.txt""#]
            var added = item
            added["arguments"] = ""
            let stream = streamAnswer([
                event(["type": "response.created", "response": ["id": "resp_1"]], named: true),
                event(["type": "response.output_item.added", "output_index": 0, "item": added], named: true),
                event(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 0, "delta": #"{"path": "#], named: true),
                event(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "output_index": 0, "delta": #""a.txt""#], named: true),
                event(["type": "response.function_call_arguments.done", "item_id": "fc_1", "output_index": 0, "arguments": #"{"path": "a.txt""#], named: true),
                event(["type": "response.output_item.done", "output_index": 0, "item": item], named: true),
                event(["type": "response.completed", "response": ["id": "resp_1", "output": [item]]], named: true),
            ])
            let mender = ToolCallMender(api: .responses, toolbox: toolbox)
            let out = try events(read(run(mender, stream, size: 17)).body).map { $0.data as? [String: Any] ?? [:] }
            let deltas = out.filter { $0["type"] as? String == "response.function_call_arguments.delta" }
            try expectEqual(deltas.count, 1, "the pieces go as one")
            try expect(same(try parsed(deltas.first?["delta"] as? String ?? ""), ["path": "a.txt"]), "whole")
            let done = try first(out.filter { $0["type"] as? String == "response.function_call_arguments.done" })
            try expectEqual(done["arguments"] as? String, #"{"path":"a.txt"}"#, "done")
            let itemDone = try first(out.filter { $0["type"] as? String == "response.output_item.done" })
            try expectEqual((itemDone["item"] as? [String: Any])?["arguments"] as? String, #"{"path":"a.txt"}"#, "item done")
            let completed = try first(out.filter { $0["type"] as? String == "response.completed" })
            let output = ((completed["response"] as? [String: Any])?["output"] as? [[String: Any]])?.first
            try expectEqual(output?["arguments"] as? String, #"{"path":"a.txt"}"#, "the finished response")
            try expectEqual(mender.report, ToolCallMender.Report(calls: 1, mended: 1, failed: 0, fixes: [.json: 1]), "counted once")

            let whole = jsonAnswer(["id": "resp_2", "output": [["type": "message", "content": []],
                                                              ["type": "function_call", "id": "fc_2", "name": "read_file", "arguments": "{'path': 'b.txt'}"]]])
            let output2 = try json(read(run(ToolCallMender(api: .responses, toolbox: toolbox), whole, size: 30)).body)["output"] as? [[String: Any]]
            try expectEqual(output2?[1]["arguments"] as? String, #"{"path":"b.txt"}"#, "whole answer")
        },

        Test(name: "tool repair: a call that can't be mended goes as it was, counted as failed") {
            let answer = jsonAnswer(["choices": [["index": 0, "message": ["role": "assistant", "tool_calls": [
                ["id": "a", "type": "function", "function": ["name": "read_file", "arguments": "not json at all"]],
                ["id": "b", "type": "function", "function": ["name": "launch_rockets", "arguments": "{}"]],
            ]]]]])
            let mender = ToolCallMender(api: .chat, toolbox: toolbox)
            try expectEqual(run(mender, answer, size: 50), answer, "unchanged")
            try expectEqual(mender.report, ToolCallMender.Report(calls: 2, mended: 0, failed: 2), "report")
        },

        Test(name: "gateway mends tool calls on their way to the app, and counts them") {
            let broken = String(decoding: streamAnswer([
                chatChunk(["role": "assistant", "content": ""]),
                chatChunk(["tool_calls": [["index": 0, "id": "call_1", "type": "function", "function": ["name": "read_file", "arguments": #"{"path": "a.txt","#]]]]),
                chatChunk([:], finish: "tool_calls"), "data: [DONE]\n\n",
            ]), as: UTF8.self)
            let engine = try FakeEngine(.raw([broken]))
            defer { engine.stop() }
            let host = FakeHost()
            host.engineAddress = engine.port
            let gateway = try makeGateway(host)
            defer { gateway.stop() }
            let request = httpRequest(json: ["model": "local", "stream": true, "tools": tools, "messages": [["role": "user", "content": "read a.txt"]]],
                                      headers: ["User-Agent": "claude-cli/2.1.3 (external, cli)"])

            var reply = try await send(request, to: gateway.port)
            var calls = try chatStream(read(Data((reply.head + "\r\n\r\n").utf8) + reply.body).body).calls
            try expect(same(try parsed(calls.first?.arguments ?? ""), ["path": "a.txt"]), "mended: \(calls)")
            try expect(ToolRepair.parseObject(calls.first?.arguments ?? "")?.mended == false, "valid JSON")
            try await waitFor("the report", seconds: 2) { !host.toolReports.isEmpty }
            try expectEqual(host.toolReports, [ToolCallMender.Report(calls: 1, mended: 1, failed: 0, fixes: [.json: 1], agent: "claude-cli")], "counted, with who asked")

            host.repairsToolCalls = false
            reply = try await send(request, to: gateway.port)
            calls = try chatStream(read(Data((reply.head + "\r\n\r\n").utf8) + reply.body).body).calls
            try expectEqual(calls.first?.arguments, #"{"path": "a.txt","#, "turned off: as the model wrote it")
            try expectEqual(host.toolReports.count, 1, "and not counted")
        },
    ]

    static func expectRead(_ text: String) throws -> (object: JSONFields, mended: Bool) {
        guard let result = ToolRepair.parseObject(text) else { throw TestFailure(description: "couldn’t read \(text)") }
        return result
    }
}
