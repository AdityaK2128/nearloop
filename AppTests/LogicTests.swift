import CryptoKit
import Foundation

/// The decisions on the agent path that need no network: which model a request goes to, reading the API key and the
/// host, rewriting a request for the engine, thinking levels, tool calls, the updater, and chat encryption.
enum LogicTests {
    static func record(engine: Engine = .kapitsa, key: String? = nil) -> ServerRecord {
        ServerRecord(pid: 1, executable: "/engine", modelPath: "/models/Loaded", modelName: "Loaded", apiId: "Loaded-abc123",
                     context: "32k", port: 8000, log: "/tmp/log", apiKey: key, engine: engine, enginePort: 8001)
    }

    static func route(_ name: String, engine: Engine = .kapitsa, key: String? = nil, authorized: Bool = true, local: Bool = true,
                      library: [LocalModel] = [testModel("Other"), testModel("Loaded", path: "/models/Loaded")]) -> String {
        switch ServerController.route(name, for: record(engine: engine, key: key), authorized: authorized, local: local, library: library) {
        case .forward: return "forward"
        case .rename(let id): return "rename \(id)"
        case .load(let model): return "load \(model.name)"
        }
    }

    /// Reads the installed Splash's engine and the Hub (NEARLOOP_TEST_OQH_LIVE=1): the oQh builds Discover › Splash lists.
    static let oqhLive: [Test] = ProcessInfo.processInfo.environment["NEARLOOP_TEST_OQH_LIVE"] == "1" ? [
        Test(name: "splash oQh (live): the installed Splash's engine and the Hub give the builds it runs", timeout: 120) {
            guard let runtime = Splash.findRuntime() else { throw TestFailure(description: "no Splash installed") }
            let support = SplashOQh.support(of: runtime)
            print("    engine \(runtime.version) at \(runtime.root.path): \(String(describing: support))")
            guard let support else { throw TestFailure(description: "engine reads no oQh") }
            let builds = await SplashOQh.builds(support: support, served: Array(Splash.families(of: runtime).keys), suggestions: Splash.suggestions(of: runtime))
            for build in builds {
                print(String(format: "    %@  %@  %.1f GB download  %.1f GB in memory  needs %d GB  %d downloads", build.id, build.family,
                             Double(build.bytes) / 1e9, Double(build.resident) / 1e9, build.memoryGB, build.downloads))
            }
            try expect(!builds.isEmpty, "some builds")
            try expect(builds.allSatisfy { $0.memoryGB > 0 && $0.resident > 0 && $0.resident < $0.bytes }, "each build's memory read from its file headers")
        },
    ] : []

    static let all: [Test] = [
        Test(name: "memory: a declined model says how to load it anyway, unless the Mac could never hold it") {
            let small = SystemMemory.shortfall("Small", needGB: 4.3, budgetGB: 0.9, margin: 2, total: 8)
            try expectEqual(small, "Not enough free memory: Small needs about 4.3 GB, and 0.9 GB is free after keeping 2.0 GB for other apps. "
                + "Close some apps, or turn off Memory Protection in Settings › Memory to load it anyway, at your own risk.")
            let big = SystemMemory.shortfall("Big", needGB: 18.2, budgetGB: 0.9, margin: 2, total: 8)
            try expectEqual(big, "Big needs about 18.2 GB, more than this Mac has (8 GB).")
            try expect(SystemMemory.shortfall("Phone", needGB: 6, budgetGB: 5, margin: 2, total: 8, with: " with a 32K-token prompt")
                .contains("about 6.0 GB with a 32K-token prompt, and 5.0 GB is free"), "what was counted")
        },
        Test(name: "kapitsa: the model types it runs come from its own message, not from the Qwen version") {
            let engine = Data(("<div>Ask anything. Kapitsa runs the model on this Mac.</div>\u{0}"
                + "Kapitsa runs the Qwen3.5 family (Qwen3.5, 3.6 and 3.8: qwen3_5, qwen3_5_moe), Qwen3.8-Flash-Next (qwen4_exp), NVIDIA's Nemotron-H (nemotron_h: Nemotron Nano, Nemotron 3.5), Nemotron Labs Dory (dory), Recursive's Flint (flint), DiffuSpace's Clover (clover_moe) and Thinking Machines' Inkling-2 (inkling2_loop).\u{0}"
                + "is Qwen3-Next, the model before Qwen3.5; Kapitsa runs the Qwen3.5 family (Qwen3.5, Qwen3.6, Qwen3.8).\u{0}").utf8)
            try expectEqual(Kapitsa.runnableTypes(in: engine),
                            ["qwen3_5", "qwen3_5_moe", "qwen4_exp", "nemotron_h", "dory", "flint", "clover_moe", "inkling2_loop"],
                            "every bracketed type, from whichever place names them")
            try expectEqual(Kapitsa.runnableTypes(in: Data("Kapitsa runs the model on this Mac.".utf8)), nil, "no types named: no list")
            if let types = Kapitsa.runnableTypes {
                try expect(!types.contains("qwen4_moe") && types.contains("qwen3_5_moe"), "the bundled engine: Qwen3.5-family yes, Qwen4-35B-A3B no")
            }
        },
        Test(name: "splash oQh: memory from the weights kept in memory, measured against Splash's own MLX build") {
            try expect(SplashOQh.streamed("language_model.model.layers.1.ple.ple_embedding.ngram_embedding.shards.0.weight"), "an MLX build's n-gram table streams")
            try expect(SplashOQh.streamed("per_layer_token_embd.weight"), "a GGUF's streams")
            try expect(!SplashOQh.streamed("language_model.model.layers.1.mlp.switch_mlp.down_proj.weight"), "experts aren't the table")
            let anchor = (memoryGB: 24, resident: Int64(20_700_000_000))
            try expectEqual(SplashOQh.memoryGB(resident: 18_200_000_000, anchor: anchor), 22, "fewer bytes in memory than the anchor, less memory")
            try expectEqual(SplashOQh.memoryGB(resident: 30_600_000_000, anchor: anchor), 36)
            try expectEqual(SplashOQh.memoryGB(resident: 20_400_000_000, anchor: nil), 24, "without an anchor, the tight share of memory")
            try expectEqual(SplashOQh.memoryGB(resident: 0, anchor: anchor), 0, "unread files: no figure")
        },
        Test(name: "downloads: time left from the last minute's speed, said in words") {
            var speed = Throughput()
            speed.record(0, at: 100)
            speed.record(10_000_000, at: 102)
            try expectEqual(speed.left(of: 1_000_000_000), nil, "not after only two seconds")
            speed.record(50_000_000, at: 110)
            try expectEqual(speed.bytesPerSecond, 5_000_000, "50 MB in 10 s")
            try expectEqual(speed.left(of: 1_000_000_000), "about 4 min left", "950 MB at 5 MB/s is 190 s, rounded up")
            speed.record(170_000_000, at: 150)
            speed.record(230_000_000, at: 180)
            try expectEqual(speed.bytesPerSecond, 2_000_000, "only the last minute counts: 60 MB from 150 s to 180 s")
            try expectEqual(speed.left(of: 7_430_000_000), "about 1 h left", "7.2 GB at 2 MB/s")
            try expectEqual(speed.left(of: 8_150_000_000), "about 1 h 6 min left")
            try expectEqual(speed.left(of: 230_000_000), "under a minute left")
            speed.record(1_000, at: 181)
            try expectEqual(speed.bytesPerSecond, nil, "fewer bytes than before starts the measure over")
            var job = SplashDownloads.Job()
            job.repositories["a/b"] = (0, 100)
            job.state = .running
            job.state = .paused
            try expectEqual(job.timeLeft, nil, "no time left while paused")
            job.state = .finished
            try expectEqual(job.status, "Installed", "a finished Splash download says Installed, not Done")
        },
        Test(name: "new on Hugging Face: each model once by its most trending build, new Qwens only, uncensored left out") {
            func row(_ id: String, type: String = "qwen4_moe", days: Double = 3, relation: String? = "quantized", base: String? = "Qwen/Big", tags: [String] = ["mlx"]) throws -> HuggingFace.Model {
                var object: [String: Any] = ["id": id, "config": ["model_type": type], "tags": tags,
                                             "createdAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(-days * 86_400))]
                if let base { object["baseModels"] = ["relation": relation as Any, "models": [["id": base]]] }
                return try JSONDecoder().decode(HuggingFace.Model.self, from: JSONSerialization.data(withJSONObject: object))
            }
            let found = [try row("zero/Big-oQ3h", tags: ["mlx", "oq", "oqh"]), try row("zero/Other-oQ3h", base: "zero/Other", tags: ["mlx", "oqh"]), try row("one/Big-3bit"), try row("one/Big-4bit"), try row("two/Big-8bit", base: "qwen/big"),
                         try row("one/Tuned-4bit", base: "one/Tuned"), try row("three/Big-Uncensored-4bit", base: "three/Big-Uncensored"),
                         try row("four/Old-4bit", days: 60, base: "four/Old"), try row("five/Other-4bit", type: "llama", base: "five/Other"),
                         try row("six/Fork", relation: "finetune"), try row("seven/Plain", base: nil), try row("eight/More", base: "eight/More-src")]
            let since = Date().addingTimeInterval(-30 * 86_400)
            var pick = await HuggingFace.newModels(found, since: since, limit: 6, runs: { _ in true }) { _ in true }
            try expectEqual(pick.map(\.id), ["one/Big-3bit", "one/Tuned-4bit", "six/Fork", "seven/Plain", "eight/More"],
                            "builds of one model (any case) show once; old, other families, uncensored and oQh builds are left out; a fine-tune is its own model")
            pick = await HuggingFace.newModels(found, since: since, limit: 2, runs: { _ in true }) { _ in true }
            try expectEqual(pick.map(\.id), ["one/Big-3bit", "one/Tuned-4bit"], "stops at the limit")
            pick = await HuggingFace.newModels(found, since: since, limit: 6, runs: { _ in true }) { !["one/Big-3bit", "one/Big-4bit", "one/Tuned-4bit"].contains($0.id) }
            try expectEqual(pick.map(\.id), ["two/Big-8bit", "six/Fork", "seven/Plain", "eight/More"],
                            "a model shows by its most trending build that fits; a model with none that fits is left out")
        },
        Test(name: "verify: an oQh build is sent to Splash, though its quantization block looks like plain MLX") {
            let plain: [String: Any] = ["model_type": "qwen4_moe", "quantization": ["bits": 3, "group_size": 64, "mode": "affine"]]
            try expectEqual(ModelScanner.quantizationError(plain), nil, "plain 3-bit MLX runs")
            var oqh = plain
            oqh["omlx_oqh"] = ["version": 2, "tensors": ["language_model.model.layers.0.mlp.shared_expert.down_proj": ["code": "t6"]]]
            try expectEqual(ModelScanner.quantizationError(oqh), ModelScanner.oqhProblem, "the oQh manifest is what decides")
        },
        Test(name: "splash oQh: the version and models are read from the engine's own messages, and builds matched to a family") {
            func engine(_ text: String) -> Data { Data(("\0junk\0" + text + "\0more\0").utf8) }
            try expectEqual(SplashOQh.support(in: engine("unsupported oQh version; Splash reads omlx_oqh version 2\0oQh version 2 requires Qwen4-35B-A3B")),
                            SplashOQh.Support(version: 2, families: ["Qwen4-35B-A3B"]), "version and model")
            try expectEqual(SplashOQh.support(in: engine("Splash reads omlx_oqh version 3")), SplashOQh.Support(version: 3, families: []), "no model named: any it serves")
            try expectEqual(SplashOQh.support(in: engine("no oQh here")), nil, "an engine without oQh")
            let families = ["Qwen3.6-35B-A3B", "Qwen4-35B-A3B", "Inkling-2-Mini"]
            try expectEqual(SplashOQh.family(of: "Jundot/Qwen4-35B-A3B-oQ3h-mtp", base: "Qwen/Qwen4-35B-A3B", among: families), "Qwen4-35B-A3B", "by its source model")
            try expectEqual(SplashOQh.family(of: "someone/Tuned-oQ4h", base: "nokeepai/Qwen4-35B-A3B-Unbound", among: families), "Qwen4-35B-A3B", "a fine-tune by its source's name")
            try expectEqual(SplashOQh.family(of: "Jundot/GLM-5.3-Flash-oQ4h-mtp", base: "zai-org/GLM-5.3-Flash", among: families), nil, "a model Splash doesn't serve")
        },
        Test(name: "library: changing the data location keeps the old models listed, and going back lists none twice") {
            let a = "/Users/me/.cache/kapitsa/models", b = "/Volumes/Fast/kapitsa/models", extra = "/Users/me/Models"
            let away = AppStore.libraries([extra], downloads: b, left: a, leftHolds: true)
            try expectEqual(away, [extra, a], "the old downloads folder stays listed")
            let back = AppStore.libraries(away, downloads: a, left: b, leftHolds: true)
            try expectEqual(back, [extra, b], "back: the downloads folder isn't listed again; the one left is")
            try expectEqual(AppStore.libraries([extra], downloads: b, left: a, leftHolds: false), [extra], "an empty folder isn't listed")
        },
        Test(name: "route: the loaded model's names, and none, go on as they are") {
            try expectEqual(route(""), "forward", "no model named")
            try expectEqual(route("Loaded-abc123"), "forward", "its API name")
            try expectEqual(route(ServeSettings.anyModel), "forward", "the name for whatever is loaded")
        },

        Test(name: "route: another Library model loads, by API name or by name") {
            let other = testModel("Other")
            try expectEqual(route(ServerController.apiId(for: other)), "load Other", "API name")
            try expectEqual(route("other"), "load Other", "name, any case")
            try expectEqual(route("Loaded"), "forward", "the loaded one by name loads nothing")
        },

        Test(name: "route: only an app that may change the model loads one") {
            try expectEqual(route("Other", authorized: false), "forward", "wrong key")
            try expectEqual(route("Other", local: false), "forward", "another computer, and the server has no key")
            try expectEqual(route("Other", key: "secret", local: false), "load Other", "another computer with the key")
            try expectEqual(route("Other", library: []), "forward", "loading on request is off")
        },

        Test(name: "route: Splash gets its own name for a model it doesn't know") {
            try expectEqual(route("gpt-4o", engine: .splash), "rename Loaded-abc123", "Splash")
            try expectEqual(route("gpt-4o"), "forward", "Kapitsa answers to any name")
        },

        Test(name: "the API key is read the way OpenAI and Anthropic apps send it") {
            var request = HTTPRequest(method: "POST", target: "/", version: "HTTP/1.1")
            request.headers = [("authorization", "Bearer  sk-123 ")]
            try expectEqual(request.apiKey, "sk-123", "Bearer")
            request.headers = [("X-Api-Key", "ant-456")]
            try expectEqual(request.apiKey, "ant-456", "x-api-key")
            request.headers = [("Authorization", "Basic abc")]
            try expectEqual(request.apiKey, nil, "another scheme")
        },

        Test(name: "only this Mac's own names count as this Mac") {
            for host in ["localhost", "localhost:8000", "LOCALHOST.", "app.localhost:3000", "127.0.0.1", "127.8.9.10:80",
                         "[::1]:8000", "[::ffff:127.0.0.1]"] {
                try expect(HTTPRequest.isLocal(host: host), "\(host) is this Mac")
            }
            for host in ["127.0.0.1.example.com", "example.com", "localhost.example.com", "10.0.0.2", "[::2]", "127.0.0.1%en0", ""] {
                try expect(!HTTPRequest.isLocal(host: host), "\(host) isn't")
            }
        },

        Test(name: "a request goes to the engine with its own host, length and no hop-by-hop headers") {
            var request = HTTPRequest(method: "POST", target: "/v1/chat/completions?x=1", version: "HTTP/1.1")
            request.headers = [("Host", "localhost:8000"), ("Connection", "keep-alive"), ("Keep-Alive", "5"),
                               ("Expect", "100-continue"), ("Content-Length", "999"), ("Authorization", "Bearer k")]
            request.body = Data(#"{"model":"a"}"#.utf8)
            let text = String(decoding: request.serialized(for: 8123), as: UTF8.self)
            try expect(text.hasPrefix("POST /v1/chat/completions?x=1 HTTP/1.1\r\nHost: 127.0.0.1:8123\r\n"), text)
            try expect(text.contains("Authorization: Bearer k\r\n"), "keeps the key")
            try expect(text.contains("Content-Length: 13\r\n"), "the body's real length")
            try expect(!text.contains("999") && !text.contains("keep-alive") && !text.contains("100-continue"), text)
            try expect(text.hasSuffix("Connection: close\r\n\r\n{\"model\":\"a\"}"), text)
        },

        Test(name: "renaming the model changes only the model") {
            var request = HTTPRequest(method: "POST", target: "/v1/chat/completions", version: "HTTP/1.1")
            request.body = Data(#"{"model":"gpt-4o","messages":[{"role":"user","content":"a/b"}]}"#.utf8)
            request.rename(to: "served")
            let object = try json(request.body)
            try expectEqual(object["model"] as? String, "served", "model")
            try expectEqual(((object["messages"] as? [[String: Any]])?.first?["content"]) as? String, "a/b", "content")
        },

        Test(name: "thinking levels are written in each API's own fields") {
            func rewritten(_ path: String, _ body: [String: Any], level: String) throws -> [String: Any] {
                var request = HTTPRequest(method: "POST", target: path, version: "HTTP/1.1")
                request.body = try JSONSerialization.data(withJSONObject: body)
                request.setThinking(level, path: path)
                return try json(request.body)
            }
            let chat = try rewritten("/v1/chat/completions", ["enable_thinking": true, "chat_template_kwargs": ["enable_thinking": true, "x": 1]], level: "low")
            try expectEqual(chat["reasoning_effort"] as? String, "low", "chat effort")
            try expect(chat["enable_thinking"] == nil, "the app's switch is gone")
            try expectEqual((chat["chat_template_kwargs"] as? [String: Any])?["x"] as? Int, 1, "other template settings stay")
            let responses = try rewritten("/v1/responses", ["reasoning": ["summary": "auto"]], level: "high")
            try expectEqual((responses["reasoning"] as? [String: Any])?["effort"] as? String, "high", "responses effort")
            try expectEqual((responses["reasoning"] as? [String: Any])?["summary"] as? String, "auto", "responses summary stays")
            let messages = try rewritten("/v1/messages", ["thinking": ["type": "enabled", "budget_tokens": 2000]], level: "minimal")
            try expectEqual((messages["thinking"] as? [String: Any])?["budget_tokens"] as? Int, 2000, "the app's budget stays")
            try expectEqual((messages["output_config"] as? [String: Any])?["effort"] as? String, "low", "Messages starts at low")
            let off = try rewritten("/v1/messages", ["thinking": ["type": "enabled"]], level: Thinking.off)
            try expectEqual((off["thinking"] as? [String: Any])?["type"] as? String, "disabled", "off")
            let ollama = try rewritten("/api/chat", [:], level: "medium")
            try expectEqual(ollama["think"] as? String, "medium", "Ollama level")
            try expectEqual(try rewritten("/api/generate", [:], level: Thinking.off)["think"] as? Bool, false, "Ollama off")
            let untouched = try rewritten("/v1/embeddings", ["input": "x"], level: "high")
            try expect(untouched["reasoning_effort"] == nil, "other paths are left alone")
        },

        Test(name: "streamed tool calls are put together piece by piece") {
            var calls: [Int: ChatToolCall] = [:]
            ChatToolCall.add([["index": 0, "id": "call_1", "function": ["name": "web_", "arguments": "{\"qu"]]], to: &calls)
            ChatToolCall.add([["index": 0, "function": ["name": "search", "arguments": "ery\": \"swift"]],
                              ["index": 1, "id": "call_2", "function": ["name": "read", "arguments": "{}"]]], to: &calls)
            ChatToolCall.add([["index": 0, "function": ["arguments": " actors\"}"]]], to: &calls)
            try expectEqual(calls[0], ChatToolCall(id: "call_1", name: "web_search", arguments: #"{"query": "swift actors"}"#), "first call")
            try expectEqual(calls[1], ChatToolCall(id: "call_2", name: "read", arguments: "{}"), "second call")
            try expectEqual(calls[0]?.argument("query"), "swift actors", "its argument")
        },

        Test(name: "a tool call a model wrote as text is never shown as the answer") {
            try expectEqual(ChatStore.withoutWrittenToolCalls("Here.\n<tool_call>{\"name\":\"x\"}</tool_call>"), "Here.", "finished")
            try expectEqual(ChatStore.withoutWrittenToolCalls("Let me look <tool_call>{\"name\":"), "Let me look", "cut off")
            try expectEqual(ChatStore.withoutWrittenToolCalls("A <function=search>q</function> B"), "A  B", "function form")
            try expectEqual(ChatStore.withoutWrittenToolCalls("plain answer"), "plain answer", "nothing to take out")
        },

        Test(name: "updater: versions compare by number") {
            try expect(Updater.isNewer("3.10", than: "3.9"), "3.10 after 3.9")
            try expect(Updater.isNewer("3.9.1", than: "3.9"), "3.9.1 after 3.9")
            try expect(Updater.isNewer("4", than: "3.99"), "4 after 3.99")
            try expect(!Updater.isNewer("3.9", than: "3.9.0"), "3.9 is 3.9.0")
            try expect(!Updater.isNewer("3.9", than: "3.10"), "3.9 before 3.10")
            try expect(!Updater.isNewer("3.9", than: "3.9"), "the same")
        },

        Test(name: "updater: a release is read from GitHub's answer, with its DMG") {
            let answer: [String: Any] = [
                "tag_name": "v3.10", "name": "Nearloop 3.10", "body": "Notes", "html_url": "https://github.com/o/r/releases/tag/v3.10",
                "assets": [["name": "Nearloop-3.10.zip", "browser_download_url": "https://example.com/a.zip", "size": 1],
                           ["name": "Nearloop-3.10.DMG", "browser_download_url": "https://example.com/Nearloop-3.10.dmg", "size": 42]],
            ]
            let release = try Updater.parse(try JSONSerialization.data(withJSONObject: answer))
            try expectEqual(release.version, "3.10", "version without the v")
            try expectEqual(release.title, "Nearloop 3.10", "title")
            try expectEqual(release.download?.absoluteString, "https://example.com/Nearloop-3.10.dmg", "the DMG")
            try expectEqual(release.size, 42, "its size")
            let bare = try Updater.parse(try JSONSerialization.data(withJSONObject: ["tag_name": "3.11"]))
            try expectEqual(bare.download, nil, "no DMG, nothing to download")
            var threw = false
            do { _ = try Updater.parse(Data("{}".utf8)) } catch { threw = true }
            try expect(threw, "an answer without a tag isn't a release")
        },

        Test(name: "chat encryption: what is sealed opens only as the same chat") {
            let key = SymmetricKey(size: .bits256)
            let id = UUID()
            let plain = Data("a private conversation".utf8)
            let sealed = try ChatCrypto.seal(plain, id: id, as: .device, key: key)
            try expectEqual(ChatCrypto.seal(of: sealed), .device, "kind of seal")
            try expect(sealed.range(of: plain) == nil, "nothing readable on disk")
            try expectEqual(try ChatCrypto.open(sealed, id: id, key: key), plain, "opens")
            for (what, attempt) in [("another chat's ID", { try ChatCrypto.open(sealed, id: UUID(), key: key) }),
                                    ("another key", { try ChatCrypto.open(sealed, id: id, key: SymmetricKey(size: .bits256)) }),
                                    ("a relabelled seal", { var copy = sealed; copy[4] = ChatSeal.vault.rawValue; return try ChatCrypto.open(copy, id: id, key: key) }),
                                    ("a changed byte", { var copy = sealed; copy[copy.count - 20] ^= 1; return try ChatCrypto.open(copy, id: id, key: key) })] {
                var opened = true
                do { _ = try attempt() } catch { opened = false }
                try expect(!opened, "\(what) doesn't open it")
            }
        },

        Test(name: "chat encryption: the locked-chats key comes back only with its password", timeout: 60) {
            let (vault, key) = try ChatCrypto.makeVault(password: "correct horse battery")
            try expect(vault.rounds >= 600_000, "at least 600,000 rounds: \(vault.rounds)")
            let right = try ChatCrypto.unwrap(vault, password: "correct horse battery")
            try expectEqual(right.map { $0.withUnsafeBytes { Data($0) } }, key.withUnsafeBytes { Data($0) }, "the right password")
            try expect(try ChatCrypto.unwrap(vault, password: "correct horse batterY") == nil, "a wrong one")
            // The same password typed with a composed or a decomposed accent is the same password.
            let (accented, _) = try ChatCrypto.makeVault(password: "caf\u{e9} au lait")
            try expect(try ChatCrypto.unwrap(accented, password: "cafe\u{301} au lait") != nil, "normalized")
        },
    ]
}
