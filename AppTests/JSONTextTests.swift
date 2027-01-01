import Foundation

/// JSON changed in its own text (`JSONFields`): what an app sends, its tools above all, reaches the model as the app
/// wrote it, whatever Nearloop sets in the request.
enum JSONTextTests {
    /// Tools as an agent writes them, with what decoding and writing them back changes: the order of their fields,
    /// decimals, escapes and white space.
    static let tools = #"""
        [{"type":"function","function":{"name":"read","description":"Read a file \u2014 \"quoted\", a\/b, {[ and \\",\#
        "parameters":{"type":"object","required":["path"],"properties":{"path":{"type":"string","description":"Path"},\#
        "scale":{"type":"number","default":0.1,"maximum":1.0}}}}}, {"type": "function", "function": {"name": "edit", \#
        "strict": false, "parameters": {"properties": {}, "type": "object"}}}]
        """#

    static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    static func thinking(_ body: String, _ level: String, path: String) -> String {
        var request = HTTPRequest(method: "POST", target: path, version: "HTTP/1.1")
        request.body = Data(body.utf8)
        request.setThinking(level, path: path)
        return text(request.body)
    }

    static let all: [Test] = [
        Test(name: "request: another model's name is all that changes in it") {
            var request = HTTPRequest(method: "POST", target: "/v1/chat/completions", version: "HTTP/1.1")
            let body = #"{"model":"gpt-4o","messages":[{"role":"user","content":"a\/b \ud83d\ude00 é"}],"temperature":0.1,"tools":\#(tools),"stream":true}"#
            request.body = Data(body.utf8)
            request.rename(to: "gpt-4o")
            try expectEqual(text(request.body), body, "the same name: nothing")
            request.rename(to: "served/one")
            try expectEqual(text(request.body), body.replacingOccurrences(of: "gpt-4o", with: "served/one"), "the name, and nothing else")
        },

        Test(name: "request: the thinking level is all that changes in it") {
            let chat = "/v1/chat/completions"
            try expectEqual(thinking(#"{"model":"m","tools":\#(tools),"top_p":0.95}"#, "low", path: chat),
                            #"{"model":"m","tools":\#(tools),"top_p":0.95,"reasoning_effort":"low"}"#, "chat, none set")
            try expectEqual(thinking(#"{"reasoning_effort":"high","enable_thinking":true,"chat_template_kwargs":{"enable_thinking":true,"b":1.0,"reasoning_effort":"x","a":2},"tools":\#(tools)}"#, Thinking.off, path: chat),
                            #"{"reasoning_effort":"none","chat_template_kwargs":{"b":1.0,"a":2},"tools":\#(tools)}"#, "chat, the app's own replaced")
            try expectEqual(thinking(#"{"reasoning":{"summary":"auto"},"tools":\#(tools)}"#, "high", path: "/v1/responses"),
                            #"{"reasoning":{"summary":"auto","effort":"high"},"tools":\#(tools)}"#, "responses")
            try expectEqual(thinking(#"{"reasoning":null,"tools":\#(tools)}"#, "high", path: "/v1/responses"),
                            #"{"reasoning":{"effort":"high"},"tools":\#(tools)}"#, "responses, null")
            let messages = "/v1/messages"
            try expectEqual(thinking(#"{"thinking":{"type":"enabled","budget_tokens":2000},"tools":\#(tools)}"#, "minimal", path: messages),
                            #"{"thinking":{"type":"enabled","budget_tokens":2000},"tools":\#(tools),"output_config":{"effort":"low"}}"#, "messages, the app's budget")
            try expectEqual(thinking(#"{"output_config":{"format":"x"},"tools":\#(tools)}"#, "high", path: messages),
                            #"{"output_config":{"format":"x","effort":"high"},"tools":\#(tools),"thinking":{"type":"adaptive"}}"#, "messages, turned on")
            try expectEqual(thinking(#"{"thinking":{"type":"adaptive"},"tools":\#(tools)}"#, Thinking.off, path: messages),
                            #"{"thinking":{"type":"disabled"},"tools":\#(tools)}"#, "messages, off")
            for (level, think) in [("medium", #""medium""#), ("high", "true"), (Thinking.off, "false")] {
                try expectEqual(thinking(#"{"think":"x","tools":\#(tools)}"#, level, path: "/api/chat"),
                                #"{"think":\#(think),"tools":\#(tools)}"#, "Ollama, \(level)")
            }
            try expectEqual(thinking(#"{"input":"x"}"#, "high", path: "/v1/embeddings"), #"{"input":"x"}"#, "another path")
        },

        Test(name: "JSON text: fields are found whatever the values hold, and changed in place") {
            let odd = " {\n \"a\" : [1, {\"b\":\"}]\\\"\"} ] ,\t\"mod\\u0065l\":\"one\", \"c\":-1.50e3 ,\"model\" :\"two\", \"d\":\"\\\\\", \"\":null}\r\n"
            guard var fields = JSONFields(Data(odd.utf8)) else { throw TestFailure(description: "couldn’t open it") }
            try expectEqual(fields.keys, ["a", "model", "c", "model", "d", ""], "names, one with an escape")
            try expectEqual(fields["a"]?.items?.map(\.text), ["1", #"{"b":"}]\""}"#], "a list's items")
            try expectEqual(fields["model"]?.string, "two", "a name that comes twice: the last, as most readers take it")
            try expectEqual(fields["d"]?.string, #"\"#, "a backslash before the closing quote")
            try expectEqual(fields["c"]?.text, "-1.50e3", "a number as written")
            try expect(fields["b"] == nil && fields["c"]?.string == nil && fields["c"]?.fields == nil && fields["c"]?.items == nil, "what isn't there")
            fields["model"] = "new"
            fields["c"] = nil
            fields["e"] = ["z": true, "y": [1, "x"]]
            try expectEqual(fields.text, #"{"a":[1, {"b":"}]\""} ],"mod\u0065l":"new","d":"\\","":null,"e":{"z":true,"y":[1,"x"]}}"#, "changed")
            try expectEqual(JSONFields(Data("{}".utf8))?.text, "{}", "an empty one")
            try expectEqual(JSONFields(Data("\u{FEFF} {\"a\":1}".utf8))?.text, #"{"a":1}"#, "after a byte order mark")
            // A part of a larger buffer, as a request's body can be.
            let buffer = Data(#"head{"a":"b"}tail"#.utf8)
            try expectEqual(JSONFields(buffer[4..<13])?["a"]?.string, "b", "inside another buffer")
        },

        Test(name: "JSON text: what isn't an object is left alone") {
            for text in ["", " ", "[]", "1", "{", "{\"a\"}", "{\"a\":}", "{\"a\":1 \"b\":2}", "{,\"a\":1}", "{\"a\":1,,\"b\":2}", "{\"a\":1}x",
                         "{\"a\":\"open}", "{\"a\":[1,2}", "{'a':1}", "{\"a\":1", "\u{FEFF}", "x{\"a\":1}"] {
                try expect(JSONFields(Data(text.utf8)) == nil, "\(text) opened")
                try expectEqual(thinking(text, "high", path: "/v1/chat/completions"), text, "sent on as it came")
            }
            try expect(JSONFields(Data(#"{"a":1}"#.data(using: .utf16LittleEndian)!)) == nil, "UTF-16")
            let deep = #"{"model":"a","x":"# + String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000) + "}"
            try expectEqual(JSONFields(Data(deep.utf8))?["model"]?.string, "a", "nested past any reader's limit, without a crash")
        },

        Test(name: "JSON text: Nearloop's own tools go out in the order they are written") {
            for (what, tools) in [("chat", WebSearch.tools), ("speed benchmark", APIBenchmark.tools), ("agent test", AgentBenchmark.tools)] {
                let items = tools.items ?? []
                try expect(items.count > 1, "\(what): \(items.count) tools")
                for tool in items {
                    try expectEqual(tool.fields?.keys, ["type", "function"], "\(what), a tool")
                    let function = tool.fields?["function"]?.fields
                    try expectEqual(function?.keys, ["name", "description", "parameters"], "\(what), its function")
                    try expectEqual(function?["parameters"]?.fields?.keys, ["type", "properties", "required"], "\(what), its parameters")
                }
                try expectEqual(ToolRepair.Toolbox(request: ["tools": tools.value as Any]).schemas.count, items.count, "\(what): read back")
                let request = JSONFields(["tools": tools, "stream": true, "messages": [["role": "user", "content": "a/b"]], "model": "m"])
                try expectEqual(request.text, #"{"messages":[{"content":"a/b","role":"user"}],"model":"m","stream":true,"tools":\#(tools.text)}"#, "\(what), in a request")
            }
            let read = AgentBenchmark.tools.items?.first?.fields?["function"]?.fields?["parameters"]?.fields?["properties"]?.fields
            try expectEqual(read?.keys, ["path", "start_line", "end_line"], "arguments too")
            try expectEqual(WebSearch.payload([WebSearch.Result(title: "A \"b\"", url: "https://e.com/a", snippet: "s")]),
                            #"{"ok":true,"provider":"\#(WebSearch.provider.title)","results":[{"title":"A \"b\"","url":"https://e.com/a","snippet":"s"}]}"#, "what a search found")
        },
    ]
}
