import Foundation

/// Splash's Energy Mode (`--gpu-share`, `POST /v1/gpu-share`): the share of GPU time Splash keeps busy, which trades
/// speed for power and fan noise. Named and sized as Splash's own app offers it. One setting for every Splash model.
enum SplashEnergy: String, CaseIterable {
    case high, balanced, saver

    /// The share of GPU time, as Splash takes it: a whole percent from 50 to 100.
    var percent: Int {
        switch self {
        case .high: return 100
        case .balanced: return 75
        case .saver: return 50
        }
    }

    var title: String {
        switch self {
        case .high: return "High Performance"
        case .balanced: return "Balanced"
        case .saver: return "Power Saver"
        }
    }

    /// Makes `mode` the Energy Mode, and changes a loaded Splash model to it at once. False when that model
    /// couldn't take it now, so it applies at its next load.
    @MainActor
    static func choose(_ mode: SplashEnergy) async -> Bool {
        Prefs.splashEnergy = mode
        let server = ServerController.shared
        guard server.owned, let record = server.record, record.engine == .splash else { return true }
        return await Splash.setGpuShare(mode.percent, port: record.enginePort ?? record.port, apiKey: server.apiKey)
    }

    var detail: String {
        switch self {
        case .high: return "Full speed."
        case .balanced: return "About three quarters of the speed, with less power and quieter fans."
        case .saver: return "About half the speed, with the least power and the quietest fans."
        }
    }
}

/// A PEFT LoRA adapter for a Splash model (`--lora DIR`): a folder holding adapter_config.json and
/// adapter_model.safetensors, applied as the model loads without changing its weights.
struct LoraAdapter: Equatable {
    let folder: String
    /// The model it was trained on, as its config names it.
    let base: String?

    var name: String { (folder as NSString).lastPathComponent }

    static let config = "adapter_config.json"
    static let weights = "adapter_model.safetensors"

    static func read(_ folder: String) -> LoraAdapter? {
        let root = URL(fileURLWithPath: folder)
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.appendingPathComponent(weights).path),
              let data = try? Data(contentsOf: root.appendingPathComponent(config)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return LoraAdapter(folder: folder, base: json["base_model_name_or_path"] as? String)
    }

    /// Hugging Face's LoRA adapters for a model, most downloaded first.
    static func searchURL(for model: LocalModel) -> URL? {
        let repo = model.engineModel.split(separator: ":").first.map(String.init) ?? model.name
        let base = repo.split(separator: "/").last.map(String.init) ?? repo
        var parts = URLComponents(string: "https://huggingface.co/models")
        parts?.queryItems = [URLQueryItem(name: "other", value: "lora"), URLQueryItem(name: "search", value: base), URLQueryItem(name: "sort", value: "downloads")]
        return parts?.url
    }
}

extension Prefs {
    /// Settings › Engine › Splash and Home: Splash's Energy Mode, for every Splash model. High Performance unless changed.
    static var splashEnergy: SplashEnergy {
        get { defaults.string(forKey: "splashEnergy").flatMap(SplashEnergy.init(rawValue:)) ?? .high }
        set { defaults.set(newValue.rawValue, forKey: "splashEnergy") }
    }

    /// Settings › Engine › Splash: a model's 16-bit weights load as 8-bit (`--weights auto`), in about half their
    /// memory. Off unless turned on.
    static var splashLighterWeights: Bool {
        get { defaults.bool(forKey: "splashLighterWeights") }
        set { defaults.set(newValue, forKey: "splashLighterWeights") }
    }

    /// Settings › Engine › Splash: Splash keeps its prompt cache on the SSD across restarts, so a conversation picked
    /// up tomorrow reads only what is new. On unless turned off.
    static var splashKeepCache: Bool {
        get { defaults.object(forKey: "splashKeepCache") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "splashKeepCache") }
    }

    /// Settings › Engine › Splash: how long Splash waits without a request before it frees the model's memory, as
    /// `--idle-release` takes it ("5m", "1h", "off"); nil leaves it to Splash.
    static var splashIdleRelease: String? {
        get { defaults.string(forKey: "splashIdleRelease").flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue ?? "", forKey: "splashIdleRelease") }
    }

    /// Settings › Engine › Splash: a model whose family Splash says takes it keeps its context in 4 bits
    /// (`--kv-format nvfp4`). Off unless turned on, as in Splash.
    static var splashFourBitKV: Bool {
        get { defaults.bool(forKey: "splashFourBitKV") }
        set { defaults.set(newValue, forKey: "splashFourBitKV") }
    }

    /// Settings › Engine › Splash: a coding agent's turn doesn't end while its thinking is open
    /// (`--strict-thinking auto`). On unless turned off.
    static var splashStrictThinking: Bool {
        get { defaults.object(forKey: "splashStrictThinking") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "splashStrictThinking") }
    }

    /// The settings a Splash model's saved prompt cache was made with, by model: it serves a later load only when
    /// they are the same.
    static var splashCacheSettings: [String: String] {
        get { defaults.dictionary(forKey: "splashCacheSettings") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "splashCacheSettings") }
    }

    /// A Splash folder picked in Settings › Engine, used before the ones Nearloop finds (`Splash.chosenRoot`).
    static var splashFolder: String? {
        get { defaults.string(forKey: "splashFolder") }
        set { defaults.set(newValue, forKey: "splashFolder") }
    }

    /// Where the Splash app was last seen (`Splash.apps`), so an update that swaps it doesn't make it disappear.
    static var splashAppPath: String? {
        get { defaults.string(forKey: "splashAppPath") }
        set { defaults.set(newValue, forKey: "splashAppPath") }
    }

    /// The prompt cache folder Splash keeps for each model, by model path, as Nearloop saw Splash hold it while serving
    /// the model: Splash names the folders by a hash. Caches keeps a model's folder while the model loads.
    static var splashCacheFolders: [String: String] {
        get { defaults.dictionary(forKey: "splashCacheFolders") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "splashCacheFolders") }
    }

    static func rememberSplashCache(_ folder: String, for model: String) {
        var folders = splashCacheFolders.filter { $0.value != folder }
        folders[model] = folder
        splashCacheFolders = folders
    }

    /// The LoRA adapter a Splash model loads with (Home › LoRA, with Experimental on); nil for none.
    static func lora(for model: LocalModel) -> LoraAdapter? {
        guard model.engine == .splash, defaults.bool(forKey: Page.experimentalKey),
              let folder = (defaults.dictionary(forKey: "loraByModel") as? [String: String])?[model.path] else { return nil }
        return LoraAdapter.read(folder)
    }

    static func setLora(_ folder: String?, for model: LocalModel) {
        var byModel = defaults.dictionary(forKey: "loraByModel") as? [String: String] ?? [:]
        byModel[model.path] = folder
        defaults.set(byModel, forKey: "loraByModel")
        if let folder { recentLoras = [folder] + recentLoras.filter { $0 != folder } }
    }

    /// LoRA folders chosen before, newest first.
    static var recentLoras: [String] {
        get { Array((defaults.stringArray(forKey: "recentLoras") ?? []).prefix(5)) }
        set { defaults.set(Array(newValue.prefix(5)), forKey: "recentLoras") }
    }
}

extension Splash {
    /// Changes a running Splash server's Energy Mode at once. True when it took it; false when the server can't
    /// (an older Splash, or one busy restarting), and the mode then applies at the next load.
    static func setGpuShare(_ percent: Int, port: Int, apiKey: String) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/gpu-share") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["percent": percent])
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return false }
        // 202: the engine takes it once the long step it's in ends.
        return status == 200 || status == 202
    }
}

extension Splash {
    /// What a saved prompt cache depends on besides the model: the weights it loads (lighter or not), its context's
    /// format when it isn't Splash's default, and its LoRA, by its whole path. (Splash's cached-state format would
    /// too; Nearloop leaves it at Splash's default.)
    static func cacheSettings(_ settings: ServeSettings) -> String {
        [settings.lighterWeights ? "8-bit weights" : "original weights", settings.kvFormat.map { _ in "4-bit context" },
         settings.lora.map { "LoRA " + $0 } ?? "no LoRA"]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// The KV cache format of 4-bit context memory, as Splash names it.
    static let fourBitKV = "nvfp4"

    /// The settings a load goes without because this Splash's options couldn't be read (`options` empty), said so it
    /// isn't a silent loss; nil when it loses none.
    static func unreadOptionsNote(_ settings: ServeSettings, options: Set<String>) -> String? {
        guard options.isEmpty else { return nil }
        var lost: [String] = []
        if settings.gpuShare < 100 { lost.append("Energy Mode") }
        if settings.lora != nil { lost.append("its LoRA") }
        if settings.lighterWeights { lost.append("Lighter 16-bit Weights") }
        if settings.persistentCache { lost.append("Keep Prompt Cache Across Restarts") }
        if settings.idleRelease != nil { lost.append("Free Memory When Idle") }
        if settings.kvFormat != nil { lost.append("4-Bit Context Memory") }
        if settings.strictThinking != nil { lost.append("Strict Thinking for Agents") }
        guard !lost.isEmpty else { return nil }
        return "Splash’s options couldn’t be read, so this load goes without \(ListFormatter.localizedString(byJoining: lost)). Load it again to retry."
    }

    /// `cacheSettings` as a person reads them: a LoRA by its folder's name. (The LoRA comes last, after parts that
    /// never hold a comma.)
    static func readable(_ cacheSettings: String) -> String {
        guard let lora = cacheSettings.range(of: ", LoRA ") else { return cacheSettings }
        let path = String(cacheSettings[lora.upperBound...])
        return cacheSettings[..<lora.upperBound] + URL(fileURLWithPath: path).lastPathComponent
    }

    /// Splash's DURATION as a person reads it: "10m" → "10 minutes", "1h" → "1 hour", "600" → "10 minutes"; nil for
    /// "off" or anything else.
    static func readableDuration(_ text: String) -> String? {
        var number = text.trimmingCharacters(in: .whitespaces).lowercased(), unit = "second"
        if let last = number.last, let name = ["s": "second", "m": "minute", "h": "hour"][last] { number.removeLast(); unit = name }
        guard var value = Double(number), value > 0, value < 1e9 else { return nil }
        if unit == "second", value >= 60, value.truncatingRemainder(dividingBy: 60) == 0 { value /= 60; unit = "minute" }
        if unit == "minute", value >= 60, value.truncatingRemainder(dividingBy: 60) == 0 { value /= 60; unit = "hour" }
        let shown = value == value.rounded() ? String(Int(value)) : String(value)
        return "\(shown) \(unit)" + (value == 1 ? "" : "s")
    }

    /// Notes a load whose saved cache can't serve it, because the model's cache was saved with other settings, and
    /// remembers these. Nil when the cache is warm, or was never saved.
    static func coldCacheNote(_ model: LocalModel, _ settings: ServeSettings) -> String? {
        guard settings.persistentCache else { return nil }
        let now = cacheSettings(settings)
        var saved = Prefs.splashCacheSettings
        let before = saved[model.path]
        saved[model.path] = now
        Prefs.splashCacheSettings = saved
        guard let before, before != now else { return nil }
        // Two LoRAs of the same name in different folders are told apart by their paths.
        let (was, is_) = readable(before) == readable(now) ? (before, now) : (readable(before), readable(now))
        return "\(model.name)’s saved prompt cache was made with \(was), so this load with \(is_) starts cold."
    }
}
