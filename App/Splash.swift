import AppKit
import Foundation

/// Splash (github.com/incoai/splash, Apache 2.0), a second engine for the models it serves. Nearloop doesn't bundle it:
/// it runs the runtime of a Splash already on this Mac (the Splash app's, or Homebrew's), and only the models Splash
/// has installed. Everything about it is asked of that runtime, never assumed: the families it serves and their
/// context windows come from its own family report, which also tells whether it runs on this Mac at all.
enum Splash {
    /// A Splash runtime: its Python, its launcher (what `splash` runs) and its version.
    struct Runtime: Equatable {
        let root: URL
        let version: String
        var python: URL { root.appendingPathComponent("python/bin/python3") }
        var launcher: URL { root.appendingPathComponent("install/launcher.py") }
        var familyReport: URL { root.appendingPathComponent("install/families.py") }
    }

    /// What the runtime reports for a family it serves.
    struct Family: Equatable {
        /// The native window, the context it serves when none is set.
        let contextTokens: Int
    }

    /// The Splash app's identity, by which Launch Services finds it wherever it is installed.
    private static let appIdentifier = "ai.inco.splash"

    /// The runtime folder inside the app, and Homebrew's beside its `splash` command: both hold python/ and install/.
    private static func runtimeFolders() -> [URL] {
        var folders = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: appIdentifier)
            .map { $0.appendingPathComponent("Contents/Resources/splash") }
        for folder in ["/opt/homebrew/bin", "/usr/local/bin"] + Kapitsa.loginPath.split(separator: ":").map(String.init) {
            let command = URL(fileURLWithPath: folder).appendingPathComponent("splash")
            guard FileManager.default.isExecutableFile(atPath: command.path) else { continue }
            // …/Cellar/splash/<version>/bin/splash → …/Cellar/splash/<version>/libexec
            folders.append(command.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("libexec"))
        }
        return folders
    }

    private static func runtime(at root: URL) -> Runtime? {
        let fm = FileManager.default
        let candidate = Runtime(root: root.standardizedFileURL, version: "")
        guard fm.isExecutableFile(atPath: candidate.python.path), fm.fileExists(atPath: candidate.launcher.path),
              fm.fileExists(atPath: candidate.familyReport.path),
              let data = try? Data(contentsOf: root.appendingPathComponent("release.json")),
              let version = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? String else { return nil }
        return Runtime(root: candidate.root, version: version)
    }

    /// The newest Splash runtime on this Mac, or nil. Reads a few small files; call it off the main thread.
    static func findRuntime() -> Runtime? {
        var seen = Set<String>()
        return runtimeFolders().compactMap { folder -> Runtime? in
            guard seen.insert(folder.resolvingSymlinksInPath().path).inserted else { return nil }
            return runtime(at: folder)
        }.max { Updater.isNewer($1.version, than: $0.version) }
    }

    private static let lock = NSLock()
    private static var reports: [String: [String: Family]] = [:]
    private static var found: Runtime?

    /// The runtime the last scan found, for starting a model without searching again.
    static var runtime: Runtime? { lock.lock(); defer { lock.unlock() }; return found }

    /// The families this runtime serves, by name: its own report (`install/families.py`, which the Splash app reads
    /// too), which runs its engine's `families` command and loads no model. Empty when the engine can't run here.
    /// Asked once per runtime version.
    static func families(of runtime: Runtime) -> [String: Family] {
        let key = runtime.root.path + "@" + runtime.version
        lock.lock()
        if let cached = reports[key] { lock.unlock(); return cached }
        lock.unlock()
        var families: [String: Family] = [:]
        if let result = try? Kapitsa.runSync(runtime.python.path, ["-u", runtime.familyReport.path], env: environment(), timeout: 30),
           result.code == 0,
           let start = result.output.firstIndex(of: "{"),
           let object = try? JSONSerialization.jsonObject(with: Data(result.output[start...].utf8)) as? [String: [String: Any]] {
            for (name, facts) in object {
                if let tokens = facts["context_tokens"] as? Int, tokens > 0 { families[name] = Family(contextTokens: tokens) }
            }
        }
        lock.lock(); reports[key] = families; lock.unlock()
        return families
    }

    /// The environment Splash runs in: the login shell's PATH, and no bytecode written into a signed app.
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Kapitsa.loginPath
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        return env
    }

    /// Where Splash keeps its installations: SPLASH_DATA_DIR, as Splash reads it, else its Application Support folder.
    static var dataFolder: URL {
        if let custom = ProcessInfo.processInfo.environment["SPLASH_DATA_DIR"], !custom.isEmpty { return URL(fileURLWithPath: custom) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Splash")
    }

    /// The Library section Splash's models are listed under.
    static var library: String { dataFolder.appendingPathComponent("models").path }

    /// The models Splash has installed (models/OWNER/REPO:VARIANT, each with the model.json Splash writes), as
    /// Library rows that run with Splash. None when no runtime is found or it can't run on this Mac.
    static func installedModels() -> [LocalModel] {
        let runtime = findRuntime()
        lock.lock(); found = runtime; lock.unlock()
        guard let runtime else { return [] }
        let families = families(of: runtime)
        guard !families.isEmpty else { return [] }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: library)
        var rows: [LocalModel] = []
        for owner in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !owner.hasPrefix(".") {
            let ownerURL = root.appendingPathComponent(owner)
            for entry in (try? fm.contentsOfDirectory(atPath: ownerURL.path)) ?? [] where !entry.hasPrefix(".") {
                let url = ownerURL.appendingPathComponent(entry)
                if let row = describe(url, runtime: runtime, families: families) { rows.append(row) }
            }
        }
        return rows.sorted { ($0.status.order, $0.name.lowercased()) < ($1.status.order, $1.name.lowercased()) }
    }

    private static func describe(_ url: URL, runtime: Runtime, families: [String: Family]) -> LocalModel? {
        guard let data = try? Data(contentsOf: url.appendingPathComponent("model.json")),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = record["model"] as? String, let familyName = record["family"] as? String,
              let files = record["files"] as? [String: [String: Any]] else { return nil }
        let fm = FileManager.default
        let library = Self.library
        // "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M" → "Inkling-2-Mini-GGUF:UD-Q4_K_M"
        var row = LocalModel(id: ModelScanner.identity(url.path), name: id.split(separator: "/").last.map(String.init) ?? id,
                             path: url.path, folder: id, library: library)
        row.engine = .splash
        row.engineModel = id
        row.format = ((record["target_format"] as? String) ?? "").uppercased()
        row.architecture = familyName
        row.size = files.filter { $0.key.hasPrefix("target/") }.reduce(Int64(0)) { $0 + Int64(($1.value["bytes"] as? Int) ?? 0) }
        row.vision = files.keys.contains { $0.hasPrefix("vision/") }
        let draft = (record["sources"] as? [String: Any]).flatMap { $0["draft"] as? [String: Any] }?["repo"] as? String
        if files.keys.contains(where: { $0.hasPrefix("draft/") }) {
            row.drafter = url.appendingPathComponent("draft").path
            row.engineDraft = draft ?? ""
        }
        // Splash reads the files where the Hugging Face cache keeps them; one that's gone (a pruned cache) means
        // Splash has to download it again, which Nearloop leaves to Splash.
        let missing = files.values.compactMap { $0["path"] as? String }.filter { !fm.fileExists(atPath: $0) }
        guard missing.isEmpty else {
            row.status = .incomplete
            row.reason = "Some of its files are no longer in the Hugging Face cache. Open it in Splash once to download them again."
            return row
        }
        guard let family = families[familyName] else {
            row.reason = "Splash \(runtime.version) doesn’t serve \(familyName) models."
            return row
        }
        row.status = .candidate
        row.reason = "Installed in Splash. Runs with the Splash \(runtime.version) engine" + (draft != nil ? " and its DFlash2 draft." : ".")
        if let entry = Registry.load()[url.path] {
            row.status = .verified
            row.reason = "Verified on this Mac" + (entry.date.map { " · \($0)" } ?? "") + ". Runs with the Splash \(runtime.version) engine."
        }
        row.nativeContext = family.contextTokens
        let presets = ModelScanner.contexts.filter { $0.1 <= family.contextTokens }
        row.contexts = presets.map(\.0) + (presets.last?.1 == family.contextTokens ? [] : ["max"])
        // Splash keeps its KV cache in 8 bits by default, half of the 16 the config-based estimate assumes.
        if let config = (try? Data(contentsOf: url.appendingPathComponent("config.json"))).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
            let text = (config["text_config"] as? [String: Any]) ?? config
            row.kvBytesPerToken = ModelScanner.kvBytesPerToken(text).map { max(1, $0 / 2) }
        }
        return row
    }

    /// The arguments of `splash serve` for a model, after the launcher.
    static func serveArguments(_ model: LocalModel, apiId: String, port: Int, contextTokens: Int?, memoryGB: Double?) -> [String] {
        var arguments = ["serve", "--model", model.engineModel, "--offline", "--port", String(port),
                         "--served-model-name", apiId, "--announce-served-name", "--no-webui",
                         "--max-cache-disk", Prefs.diskCache]
        if let contextTokens { arguments += ["--max-context", String(contextTokens)] }
        if let memoryGB { arguments += ["--max-memory", "\(Int(memoryGB * 1024))M"] }
        if Prefs.shareOnNetwork { arguments += ["--host", "0.0.0.0"] }
        if !Prefs.apiKey.isEmpty { arguments += ["--api-key", Prefs.apiKey] }
        return arguments
    }

    /// What the running server reports once it's ready (`/status`): the context it serves and the memory it holds.
    static func servedStatus(port: Int, apiKey: String) async -> (context: Int?, allocated: String?) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/status") else { return (nil, nil) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        let bytes = (object["memory_actual"] as? [String: Any])?["allocated_bytes"] as? Int
        return (object["maximum_context_tokens"] as? Int, bytes.map { String(format: "%.1f GB", Double($0) / 1_073_741_824) })
    }
}
