import Foundation

/// Splash 1.8.1's options in Nearloop: Energy Mode, LoRA adapters and lighter 16-bit weights reach `splash serve`
/// only when the installed Splash takes them, and a load with them keeps its own memory measurement.
enum SplashOptionsTests {
    static func splashModel(_ name: String) -> LocalModel {
        var model = testModel(name)
        model.engine = .splash
        model.engineModel = "unsloth/\(name)-GGUF:UD-Q4_K_M"
        return model
    }

    /// Runs `body` with Experimental on and Splash's options at their defaults, then puts them back.
    static func withPrefs(_ body: () throws -> Void) rethrows {
        let keys = ["splashEnergy", "splashLighterWeights", "loraByModel", "recentLoras", Page.experimentalKey,
                    "splashKeepCache", "splashCacheSettings", "diskCache", "splashIdleRelease", "splashFourBitKV", "splashStrictThinking"]
        defer { keys.forEach { Prefs.defaults.removeObject(forKey: $0) } }
        Prefs.defaults.set(true, forKey: Page.experimentalKey)
        try body()
    }

    static func loraFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-lora-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"base_model_name_or_path": "Qwen/Qwen4-35B-A3B", "r": 16}"#.utf8).write(to: folder.appendingPathComponent(LoraAdapter.config))
        try Data().write(to: folder.appendingPathComponent(LoraAdapter.weights))
        return folder
    }

    static let all: [Test] = [
        Test(name: "splash options: the prompt cache is kept across restarts when Splash takes it, and not when the cache is off") {
            try withPrefs {
                let model = splashModel("Qwen4")
                let on = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expect(on.persistentCache, "on by default")
                try expect(Splash.serveArguments(model, on, options: ["--persistent-cache"]).contains("--persistent-cache"), "passed")
                try expect(!Splash.serveArguments(model, on, options: []).contains("--persistent-cache"), "not to a Splash without it")
                Prefs.defaults.set("0", forKey: "diskCache")
                try expect(!ServeSettings(model: model, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil).persistentCache, "cache off")
                Prefs.defaults.removeObject(forKey: "diskCache")
                Prefs.splashKeepCache = false
                try expect(!ServeSettings(model: model, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil).persistentCache, "turned off")
                try expect(!ServeSettings(model: testModel("Kapitsa one"), context: "max", port: 8123, apiId: "k", memoryBudgetGB: nil).persistentCache,
                           "Kapitsa keeps its own always")
            }
        },
        Test(name: "splash options: a load with other weights or LoRA than the saved cache says it starts cold, once") {
            try withPrefs {
                let model = splashModel("Qwen4")
                let plain = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expectEqual(Splash.coldCacheNote(model, plain), nil, "first load: nothing saved yet")
                try expectEqual(Splash.coldCacheNote(model, plain), nil, "same settings: warm")
                Prefs.splashLighterWeights = true
                let lighter = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expect(Splash.coldCacheNote(model, lighter)?.contains("starts cold") == true, "changed: cold")
                try expectEqual(Splash.coldCacheNote(model, lighter), nil, "the next load with them is warm again")
                let folder = try loraFolder()
                defer { try? FileManager.default.removeItem(at: folder) }
                Prefs.setLora(folder.path, for: model)
                let withLora = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                let note = Splash.coldCacheNote(model, withLora) ?? ""
                try expect(note.hasSuffix("load with 8-bit weights, LoRA \(folder.lastPathComponent) starts cold."), "named, not its path: \(note)")
                try expect(!note.contains(folder.deletingLastPathComponent().path), "no folder path: \(note)")
            }
        },
        Test(name: "splash options: a load that goes without settings because Splash's options couldn't be read says which") {
            try withPrefs {
                let model = splashModel("Qwen4")
                Prefs.splashLighterWeights = true
                let settings = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                let note = Splash.unreadOptionsNote(settings, options: []) ?? ""
                try expect(note.contains("Lighter 16-bit Weights") && note.contains("Keep Prompt Cache Across Restarts"), note)
                try expectEqual(Splash.unreadOptionsNote(settings, options: ["--weights"]), nil, "read: nothing to say")
                Prefs.splashLighterWeights = false
                Prefs.splashKeepCache = false
                Prefs.splashStrictThinking = false
                let plain = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expectEqual(Splash.unreadOptionsNote(plain, options: []), nil, "nothing asked for, nothing lost")
            }
        },
        Test(name: "splash options: a Splash keeping its cache gets one stop signal and time to save it") {
            var record = ServerRecord(pid: 1, executable: "", modelPath: "", modelName: "", apiId: "", context: "", port: 0, log: "")
            try expectEqual(ServerController.stopGrace(record).signal, SIGINT, "Kapitsa as before")
            record.engine = .splash
            record.persistentCache = true
            try expectEqual(ServerController.stopGrace(record).signal, SIGTERM)
            try expect(ServerController.stopGrace(record).seconds >= 6, "longer than its saving takes")
        },
        Test(name: "splash options: Energy Mode, a LoRA and lighter weights reach splash serve when it takes them") {
            try withPrefs {
                let folder = try loraFolder()
                defer { try? FileManager.default.removeItem(at: folder) }
                let model = splashModel("Qwen4")
                Prefs.splashEnergy = .balanced
                Prefs.splashLighterWeights = true
                Prefs.setLora(folder.path, for: model)
                let settings = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expectEqual(settings.gpuShare, 75)
                try expectEqual(settings.lora, folder.path)
                try expect(settings.lighterWeights, "lighter weights are on")
                let all: Set<String> = ["--gpu-share", "--lora", "--weights"]
                let arguments = Splash.serveArguments(model, settings, options: all).joined(separator: " ")
                try expect(arguments.contains("--gpu-share 75"), arguments)
                try expect(arguments.contains("--lora \(folder.path)"), arguments)
                try expect(arguments.contains("--weights auto"), arguments)
                // An older Splash, without these options, still starts: none of them is passed.
                let older = Splash.serveArguments(model, settings, options: []).joined(separator: " ")
                try expect(!older.contains("--gpu-share") && !older.contains("--lora") && !older.contains("--weights"), older)
                // High Performance is Splash's default: nothing is passed.
                Prefs.splashEnergy = .high
                let full = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expect(!Splash.serveArguments(model, full, options: all).contains("--gpu-share"), "full speed passes no share")
            }
        },
        Test(name: "splash options: they apply to Splash models only, and a LoRA only with Experimental on") {
            try withPrefs {
                let folder = try loraFolder()
                defer { try? FileManager.default.removeItem(at: folder) }
                Prefs.splashEnergy = .saver
                Prefs.splashLighterWeights = true
                let kapitsa = testModel("Qwen4-MLX")
                Prefs.setLora(folder.path, for: kapitsa)
                let other = ServeSettings(model: kapitsa, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil)
                try expectEqual(other.gpuShare, 100)
                try expect(other.lora == nil && !other.lighterWeights, "a Kapitsa model gets none of Splash's options")
                let model = splashModel("Qwen4")
                Prefs.setLora(folder.path, for: model)
                Prefs.defaults.set(false, forKey: Page.experimentalKey)
                try expect(Prefs.lora(for: model) == nil, "LoRA is experimental")
            }
        },
        Test(name: "splash options: a LoRA folder needs its config and weights; its base model is read") {
            let folder = try loraFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let adapter = LoraAdapter.read(folder.path)
            try expectEqual(adapter?.base, "Qwen/Qwen4-35B-A3B")
            try expectEqual(adapter?.name, folder.lastPathComponent)
            try FileManager.default.removeItem(at: folder.appendingPathComponent(LoraAdapter.weights))
            try expect(LoraAdapter.read(folder.path) == nil, "no weights, no adapter")
            try expect(LoraAdapter.read("/nonexistent") == nil, "no folder")
        },
        Test(name: "splash options: a load with a LoRA or lighter weights is measured apart, a loop alone as before") {
            try expectEqual(ServeSettings.variant(loop: nil, lora: nil, lighterWeights: false), nil)
            try expectEqual(ServeSettings.variant(loop: "3 passes", lora: nil, lighterWeights: false), "3 passes", "the key measurements already have")
            try expectEqual(ServeSettings.variant(loop: nil, lora: "style", lighterWeights: true), "LoRA style · 8-bit weights")
            try withPrefs {
                let model = splashModel("Qwen4")
                let plain = SystemMemory.measureKey(model)
                Prefs.splashLighterWeights = true
                try expect(SystemMemory.measureKey(model) != plain, "lighter weights get their own measurement")
                try expectEqual(SystemMemory.measureKey(testModel("Other")), "/models/Other", "a Kapitsa model is unaffected")
            }
        },
        Test(name: "splash options: Energy Mode's shares are Splash's own range") {
            try expectEqual(SplashEnergy.allCases.map(\.percent), [100, 75, 50])
            try expect(SplashEnergy.allCases.allSatisfy { (50...100).contains($0.percent) }, "50 to 100")
            Prefs.defaults.removeObject(forKey: "splashEnergy")
            try expectEqual(Prefs.splashEnergy, .high, "full speed unless changed")
        },
        Test(name: "splash options: idle release, 4-bit context and strict thinking reach splash serve when it takes them") {
            try withPrefs {
                var model = splashModel("Qwen4")
                model.fourBitKV = true
                let plain = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                try expectEqual(plain.idleRelease, nil, "Splash's own wait unless one is chosen")
                try expectEqual(plain.kvFormat, nil, "4-bit context is off unless turned on")
                try expectEqual(plain.strictThinking, "auto", "strict thinking for agents is on unless turned off")
                Prefs.splashIdleRelease = "30m"
                Prefs.splashFourBitKV = true
                let chosen = ServeSettings(model: model, context: "max", port: 8123, apiId: "qwen4", memoryBudgetGB: nil)
                let all: Set<String> = ["--idle-release", "--kv-format", "--strict-thinking"]
                let arguments = Splash.serveArguments(model, chosen, options: all).joined(separator: " ")
                for expected in ["--idle-release 30m", "--kv-format nvfp4", "--strict-thinking auto"] { try expect(arguments.contains(expected), arguments) }
                let older = Splash.serveArguments(model, chosen, options: []).joined(separator: " ")
                try expect(!older.contains("--idle-release") && !older.contains("--kv-format") && !older.contains("--strict-thinking"), older)
                // A model whose family doesn't take 4-bit context keeps Splash's default.
                model.fourBitKV = false
                try expectEqual(ServeSettings(model: model, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil).kvFormat, nil)
                Prefs.splashStrictThinking = false
                try expectEqual(ServeSettings(model: model, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil).strictThinking, nil)
                Prefs.splashIdleRelease = nil
                try expectEqual(Prefs.splashIdleRelease, nil, "cleared back to Splash's own")
                // A Kapitsa model takes none of them.
                var kapitsa = testModel("Qwen3.8")
                kapitsa.fourBitKV = true
                Prefs.splashStrictThinking = true
                let other = ServeSettings(model: kapitsa, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil)
                try expect(other.idleRelease == nil && other.kvFormat == nil && other.strictThinking == nil, "Kapitsa model")
            }
        },
        Test(name: "splash options: 4-bit context keeps its own memory measurement, a smaller estimate and its own prompt cache") {
            try withPrefs {
                var model = splashModel("Qwen4")
                model.fourBitKV = true
                model.kvBytesPerToken = 16_000
                let plainKey = SystemMemory.measureKey(model)
                try expectEqual(SystemMemory.kvBytesPerToken(model)?.bytes, 16_000)
                Prefs.splashFourBitKV = true
                try expect(SystemMemory.measureKey(model) != plainKey, "a 4-bit load is measured apart")
                try expectEqual(SystemMemory.kvBytesPerToken(model)?.bytes, 9_000, "4.5 bits a value against 8")
                // Before a 4-bit load is measured, an 8-bit load's tokens in memory stand for 8 / 4.5 times as many.
                var residents = Prefs.residentMeasured
                residents[model.path] = 450_000
                Prefs.residentMeasured = residents
                defer { var back = Prefs.residentMeasured; back[model.path] = nil; back[SystemMemory.measureKey(model)] = nil; Prefs.residentMeasured = back }
                try expectEqual(SystemMemory.residentTokens(model), 800_000, "unmeasured 4-bit load")
                residents[SystemMemory.measureKey(model)] = 900_000
                Prefs.residentMeasured = residents
                try expectEqual(SystemMemory.residentTokens(model), 900_000, "its own measurement once it has one")
                Prefs.splashFourBitKV = false
                try expectEqual(SystemMemory.residentTokens(model), 450_000, "8-bit as measured")
                Prefs.splashFourBitKV = true
                let settings = ServeSettings(model: model, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil)
                try expectEqual(Splash.cacheSettings(settings), "original weights, 4-bit context, no LoRA")
                try expect(Splash.coldCacheNote(model, settings) == nil, "first load: nothing saved before")
                Prefs.splashFourBitKV = false
                let back = ServeSettings(model: model, context: "max", port: 8123, apiId: "q", memoryBudgetGB: nil)
                try expectEqual(Splash.cacheSettings(back), "original weights, no LoRA", "Splash's default as before")
                let note = Splash.coldCacheNote(model, back) ?? ""
                try expect(note.contains("4-bit context") && note.contains("starts cold"), note)
                try expectEqual(Splash.readable("original weights, 4-bit context, LoRA /a/b/style"), "original weights, 4-bit context, LoRA style")
                try expectEqual(Splash.readable("8-bit weights, LoRA /x/y"), "8-bit weights, LoRA y")
                try expectEqual(Splash.readable("original weights, no LoRA"), "original weights, no LoRA")
            }
        },
        Test(name: "splash options: defaults are read from splash serve's help, and durations read as words") {
            let help = """
            usage: launcher.py serve [-h] --model MODEL [--idle-release DURATION]
                                     [--kv-format {int8,bf16,nvfp4}]

            options:
              -h, --help            show this help message and exit
              --kv-format {int8,bf16,nvfp4}
                                    target KV cache storage (default: int8); bf16 uses
                                    about twice the memory
              --idle-release DURATION
                                    time without a request before the engine unwires its
                                    memory and frees the weights: seconds, or with an s, m
                                    or h suffix, e.g. 30m (default: 10m); off keeps both
              --decode-share SHARE  decode time owed per unit of prefill time (default:
                                    0.5; 0 alternates one command each)
              --no-webui            serve no web page
            """
            let defaults = Splash.defaults(inHelp: help)
            try expectEqual(defaults["--kv-format"], "int8")
            try expectEqual(defaults["--idle-release"], "10m")
            try expectEqual(defaults["--decode-share"], "0.5; 0 alternates one command each")
            try expectEqual(defaults["--no-webui"], nil)
            try expectEqual(Splash.readableDuration("10m"), "10 minutes")
            try expectEqual(Splash.readableDuration("1h"), "1 hour")
            try expectEqual(Splash.readableDuration("600"), "10 minutes")
            try expectEqual(Splash.readableDuration("90s"), "90 seconds")
            try expectEqual(Splash.readableDuration("7200"), "2 hours")
            try expectEqual(Splash.readableDuration("off"), nil)
        },
        Test(name: "splash options: a family's KV formats come from Splash's report") {
            let qwen4: [String: Any] = ["context_tokens": 262_144, "kv_formats": ["int8", "bf16", "nvfp4"]]
            let other: [String: Any] = ["context_tokens": 262_144, "kv_formats": ["int8", "bf16"]]
            let older: [String: Any] = ["context_tokens": 262_144]
            try expect(Splash.Family.reported(qwen4, takesLoops: false)?.kvFormats.contains(Splash.fourBitKV) == true, "listed")
            try expect(Splash.Family.reported(other, takesLoops: false)?.kvFormats.contains(Splash.fourBitKV) == false, "not listed")
            try expectEqual(Splash.Family.reported(older, takesLoops: false)?.kvFormats, [], "a Splash that doesn't list them")
        },
        Test(name: "splash options: Home knows when Splash freed the model's memory, and when it read it back") {
            var stats = LogStats(engine: .splash)
            _ = stats.consume("18:03:44 Weights loaded in 25.86 s.")
            try expect(!stats.weightsReleased, "loaded")
            _ = stats.consume("18:13:49 Weights released after 600 s without a request; the next request restores them")
            try expect(stats.weightsReleased, "released when idle")
            _ = stats.consume("18:20:01 Weights restored in 9.12 s.")
            try expect(!stats.weightsReleased, "restored")
            _ = stats.consume("18:40:01 Weights released on request; the next request restores them")
            try expect(stats.weightsReleased, "released on request")
            try expectEqual(stats.requests.count, 0, "none of these is a request")
        },
        Test(name: "splash: a finished request is read from its log line, dated (1.9.3 on) or not") {
            // As Splash 1.9.1 and 1.9.3 print them.
            for date in ["", "2026-12-31 "] {
                var stats = LogStats(engine: .splash)
                try expect(stats.consume(date + "19:07:06 Done · request 3 · input 1,234 · cached 1,000 · output 56 · TTFT 0.4s · 41.2 tok/s · 3.1 tok/cycle"), "\(date)done")
                try expect(stats.consume(date + "19:07:06 Done · request 4 · input 1,234 · cached 0 · deduplicated 512 · output 56 · tools 2·ab12 · TTFT 0.4s · 41.2 tok/s · 3.1 tok/cycle"), "\(date)with tools")
                try expect(stats.consume(date + "19:07:06 Cancelled · request 5 · input 1,234 · cached 0 · output 0"), "\(date)cancelled")
                try expect(!stats.consume(date + "19:07:06 Started · request 6 · input 1,234 · cached 0"), "\(date)only started")
                try expectEqual(stats.requests.count, 3, "\(date)requests")
                try expectEqual(stats.requests[0].prompt, 1234, "\(date)prompt")
                try expectEqual(stats.requests[0].cached, 1000, "\(date)cached")
                try expectEqual(stats.requests[0].tokensPerSecond, 41.2, "\(date)speed")
                try expectEqual(stats.requests[0].prefillMs, 400, "\(date)time to first token")
                try expectEqual(stats.requests[0].draftYield, 3.1, "\(date)draft yield")
                try expectEqual(stats.requests[1].tokensPerSecond, 41.2, "\(date)speed with tools")
                try expectEqual(stats.requests[2].finish, "cancelled", "\(date)finish")
                try expect(abs((stats.meanSpeed ?? 0) - 41.2) < 0.01, "\(date)mean speed")
            }
        },
        Test(name: "splash: the agents are its commands that connect one, however its help wraps") {
            let agents = ["claude", "opencode", "codex", "hermes", "pi"]
            let lines = agents.map { "    \($0.padding(toLength: 20, withPad: " ", startingAt: 0))connect \($0) to the running server" }.joined(separator: "\n")
            // 1.9.1's help, then 1.9.3's, whose two new commands push the list to a second line.
            let earlier = """
                usage: splash [-h] [--version] {serve,claude,opencode,codex,hermes,pi} ...

                positional arguments:
                  {serve,claude,opencode,codex,hermes,pi}
                    serve               run the local server; Ctrl+C stops it

                """ + lines
            let later = """
                usage: splash [-h] [--version]
                              {list,remove,serve,claude,opencode,codex,hermes,pi} ...

                Serve in the foreground, list or remove installed models, or connect an installed
                agent to the local server.

                positional arguments:
                  {list,remove,serve,claude,opencode,codex,hermes,pi}
                    list                list the installed models, their sizes and commits
                    remove              delete an installed model's files that no other model
                                        uses
                    serve               run the local server; Ctrl+C stops it

                """ + lines
            try expectEqual(Splash.agents(inHelp: earlier), agents, "1.9.1")
            try expectEqual(Splash.agents(inHelp: later), agents, "1.9.3")
            try expectEqual(Splash.agents(inHelp: later.replacingOccurrences(of: "connect ", with: "start ")), agents, "described in other words")
            try expectEqual(Splash.agents(inHelp: "error: no such file"), [], "no help")
        },
        Test(name: "home: a model already on this Mac, by any engine and in any state, isn't recommended again") {
            var heretic = splashModel("Qwen4-35B-A3B-Heretic-GGUF:IQ4_XS")
            heretic.architecture = "Qwen4-35B-A3B"
            heretic.status = .incomplete
            heretic.drive = DriveTrouble(name: "External", disconnected: true)
            try expect(AppStore.contains([heretic], family: "Qwen4-35B-A3B"), "Splash's own, its drive unplugged")
            var mlx = testModel("qwen4-35b-a3b-4bit")
            mlx.architecture = "qwen4_moe"
            mlx.status = .unsupported
            try expect(AppStore.contains([mlx], family: "Qwen4-35B-A3B"), "another engine's, by its name")
            try expect(!AppStore.contains([mlx], family: "Qwen3.6-35B-A3B"), "another model")
            var drafter = testModel("Qwen4-35B-A3B-DFlash")
            drafter.status = .companion
            try expect(!AppStore.contains([drafter], family: "Qwen4-35B-A3B"), "a drafter alone isn't the model")
            try expect(!AppStore.contains([mlx], family: ""), "no family named")
        },
        Test(name: "drives: a drive that isn't connected is told from a file that's missing") {
            let gone = DriveTrouble.at("/Volumes/Nearloop-No-Such-Drive-\(UUID().uuidString.prefix(6))/models/model.safetensors")
            try expect(gone?.disconnected == true, "no such drive mounted")
            try expect(gone?.summary.hasSuffix("isn’t connected.") == true, gone?.summary ?? "")
            try expectEqual(DriveTrouble.at(NSHomeDirectory() + "/no-such-folder/model.gguf"), nil, "the startup disk")
            try expectEqual(DriveTrouble.at(FileManager.default.temporaryDirectory.appendingPathComponent("gone.gguf").path), nil)
            try expectEqual(DriveTrouble.at("/Volumes"), nil, "no drive named")
            let two = DriveTrouble.of(["/Volumes/Nearloop-Gone-B/a", "/Volumes/Nearloop-Gone-A/b", "/Volumes/Nearloop-Gone-B/c", "/tmp/x"])
            try expectEqual(two.map(\.name), ["Nearloop-Gone-A", "Nearloop-Gone-B"], "each drive once, by name")
        },
    ]
}
