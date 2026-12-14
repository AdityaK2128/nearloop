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
                    "splashKeepCache", "splashCacheSettings", "diskCache"]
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
    ]
}
