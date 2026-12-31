import AppKit
import Foundation
import SwiftUI

/// Splash (github.com/incoai/splash, Apache 2.0), a second engine for the models it serves. Nearloop doesn't bundle it:
/// it runs the runtime of a Splash on this Mac (the Splash app's, Homebrew's, the engine Nearloop installs on first
/// use, `SplashInstall`, the unofficial M1/M2 build, `SplashPort`, or a folder picked in Settings › Engine), and only
/// the models Splash has installed. Everything about it is asked of that runtime, never assumed: the families it serves and their
/// context windows come from its own family report, which also tells whether it runs on this Mac at all.
enum Splash {
    /// A Splash runtime: its Python, its launcher (what `splash` runs) and its version.
    struct Runtime: Equatable {
        let root: URL
        let version: String
        var python: URL { root.appendingPathComponent("python/bin/python3") }
        var launcher: URL { root.appendingPathComponent("install/launcher.py") }
        var familyReport: URL { root.appendingPathComponent("install/families.py") }
        /// Its native engine: engine/splash in a release, build/splash in a source checkout (as install/paths.py says).
        var engine: URL? {
            ["engine/splash", "build/splash"].map { root.appendingPathComponent($0) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
    }

    /// What the runtime reports for a family it serves.
    struct Family: Equatable {
        /// The native window, the context it serves when none is set.
        let contextTokens: Int
        /// Whether its models run a loop adapter (`--loop-adapter`): the runtime's serve takes the option and the
        /// family's report doesn't list it among the ones it can't use.
        var loops = false
        /// The KV cache formats its models take (`--kv-format`), as the report lists them; empty from a Splash that
        /// doesn't list them.
        var kvFormats: [String] = []

        /// A family from its report's facts; nil without a context window. `takesLoops`: whether the runtime's serve
        /// has `--loop-adapter` at all.
        static func reported(_ facts: [String: Any], takesLoops: Bool) -> Family? {
            guard let tokens = facts["context_tokens"] as? Int, tokens > 0 else { return nil }
            let unusable = facts["unusable"] as? [String]
            let loops = (facts["loops"] as? Bool) ?? unusable.map { !$0.contains("--loop-adapter") } ?? false
            return Family(contextTokens: tokens, loops: takesLoops && loops, kvFormats: facts["kv_formats"] as? [String] ?? [])
        }
    }

    /// The Splash app's identity, by which Launch Services finds it wherever it is installed.
    private static let appIdentifier = "ai.inco.splash"
    /// Where the Splash app keeps its engine.
    static let appRuntime = "Contents/Resources/splash"

    /// The runtime folder inside the app, Homebrew's beside its `splash` command, the engine Nearloop installed
    /// (`SplashInstall`, by its version folder, so what runs from it is found by that path), and the M1/M2 port
    /// (`SplashPort`) wherever its installer or its app put it: each holds python/ and install/.
    private static func runtimeFolders() -> [URL] {
        var folders = apps(listed: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: appIdentifier))
            .map { $0.appendingPathComponent(appRuntime) }
        let commandFolders = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
            + Kapitsa.loginPath.split(separator: ":").map(String.init)
        for folder in commandFolders {
            let command = URL(fileURLWithPath: folder).appendingPathComponent("splash")
            guard FileManager.default.isExecutableFile(atPath: command.path) else { continue }
            // …/Cellar/splash/<version>/bin/splash → …/Cellar/splash/<version>/libexec
            folders.append(command.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("libexec"))
        }
        if let own = SplashInstall.installed { folders.append(own) }
        folders += SplashPort.runtimeFolders(commandFolders: commandFolders)
        return folders
    }

    /// A Splash folder picked in Settings › Engine, as the runtime folder it holds: the folder itself, an app's
    /// (Splash.app, or the port's), Homebrew's version folder, or a folder whose `current` link names one (the
    /// port's install folder, or Nearloop's). Nil when none of them is a Splash runtime.
    static func runtimeRoot(picked: URL) -> URL? {
        ([picked, picked.appendingPathComponent(appRuntime), picked.appendingPathComponent("libexec"),
          picked.appendingPathComponent("current").resolvingSymlinksInPath()] + otherAppRuntimes(picked))
            .first { runtime(at: $0) != nil }?.standardizedFileURL
    }

    /// The folders in an app's Resources besides `appRuntime`, for an app that keeps its engine under another name.
    static func otherAppRuntimes(_ app: URL) -> [URL] {
        let resources = app.appendingPathComponent("Contents/Resources")
        return ((try? FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent != (appRuntime as NSString).lastPathComponent }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("release.json").path) }
    }

    /// The folder picked in Settings › Engine, while it still holds a Splash.
    static var chosenRoot: URL? {
        Prefs.splashFolder.map { URL(fileURLWithPath: $0) }.flatMap(runtimeRoot(picked:))
    }

    /// The Splash apps on this Mac: those Launch Services lists, and the one Nearloop remembers, which Launch Services
    /// can briefly lose track of when an update swaps the app (the old copy's record follows it to the Bin). The one
    /// remembered stays so while a Splash app is there, whatever else Launch Services lists meanwhile; when it's gone
    /// (moved, deleted), the first listed is remembered instead.
    static func apps(listed: [URL], remembered: String? = Prefs.splashAppPath) -> [URL] {
        var apps = listed.filter { isSplashApp($0) }
        let kept = remembered.map { URL(fileURLWithPath: $0) }.flatMap { isSplashApp($0) ? $0 : nil }
        if let kept, !apps.contains(where: { $0.standardizedFileURL.path == kept.standardizedFileURL.path }) { apps.append(kept) }
        if kept == nil, let first = apps.first { Prefs.splashAppPath = first.standardizedFileURL.path }
        return apps
    }

    /// Whether `app` is a Splash app, not in a Bin (the home folder's, or another disk's).
    static func isSplashApp(_ app: URL) -> Bool {
        let path = app.standardizedFileURL.path
        guard !path.contains("/.Trash/"), !path.contains("/.Trashes/"),
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] else { return false }
        return info["CFBundleIdentifier"] as? String == appIdentifier
    }

    static func runtime(at root: URL) -> Runtime? {
        let fm = FileManager.default
        let candidate = Runtime(root: root.standardizedFileURL, version: "")
        guard fm.isExecutableFile(atPath: candidate.python.path), fm.fileExists(atPath: candidate.launcher.path),
              fm.fileExists(atPath: candidate.familyReport.path),
              let data = try? Data(contentsOf: root.appendingPathComponent("release.json")),
              let version = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? String else { return nil }
        return Runtime(root: candidate.root, version: version)
    }

    /// The Splash runtime Nearloop uses, or nil: the first of `preferred` that runs on this Mac, else the first.
    /// With one Splash it reads a few small files; with more it asks them in turn whether they run here (their family
    /// report, kept once read), so an official Splash that can't run on an M1 or M2 gives way to the port. The one it
    /// finds is remembered (`runtime`), so whoever looks for Splash, everything after uses that one. Call it off the
    /// main thread.
    static func findRuntime() -> Runtime? {
        var seen = Set<String>()
        var found = runtimeFolders().compactMap { folder -> Runtime? in
            guard seen.insert(folder.resolvingSymlinksInPath().path).inserted else { return nil }
            return runtime(at: folder)
        }
        if let chosen = chosenRoot, seen.insert(chosen.resolvingSymlinksInPath().path).inserted, let runtime = runtime(at: chosen) {
            found.append(runtime)
        }
        let ordered = preferred(found, chosen: chosenRoot) { SplashUpdate.install(of: $0).isOfficial }
        let picked = pick(ordered) { !families(of: $0).isEmpty }
        lock.withLock { Splash.found = picked }
        return picked
    }

    /// The first of `ordered` that runs here, else the first (so what's shown is why the preferred one can't).
    /// `runs` is asked only when there is more than one.
    static func pick(_ ordered: [Runtime], runs: (Runtime) -> Bool) -> Runtime? {
        guard ordered.count > 1 else { return ordered.first }
        return ordered.first(where: runs) ?? ordered.first
    }

    /// The order Splashes are tried in: the folder picked in Settings › Engine, then official Splash (the app,
    /// Homebrew's, Nearloop's own), then other builds such as the M1/M2 port; newest first within each. Official
    /// comes first whatever the version, so on a Mac that runs it a port's "1.8.2-m1.1" never wins over "1.8.2".
    static func preferred(_ runtimes: [Runtime], chosen: URL?, official: (Runtime) -> Bool) -> [Runtime] {
        let chosenPath = chosen?.resolvingSymlinksInPath().path
        func rank(_ runtime: Runtime) -> Int {
            if runtime.root.resolvingSymlinksInPath().path == chosenPath { return 0 }
            return official(runtime) ? 1 : 2
        }
        return runtimes.sorted { a, b in
            rank(a) != rank(b) ? rank(a) < rank(b) : Updater.isNewer(a.version, than: b.version)
        }
    }

    private static let lock = NSLock()
    private static var reports: [String: [String: Family]] = [:]
    private static var deviceChecks: [String: String?] = [:]
    /// When a runtime last failed to answer. A Mac that is busy, as after it starts, can take too long over one check,
    /// which says nothing about Splash: no answer is kept, only not asked for again right away.
    private static var unanswered: [String: Date] = [:]
    static let askAgainAfter: TimeInterval = 60

    private static func key(_ runtime: Runtime) -> String { runtime.root.path + "@" + runtime.version }

    /// Whether this runtime failed to answer within the last minute, so nothing is known about it yet.
    static func silent(_ runtime: Runtime) -> Bool {
        lock.withLock { unanswered[key(runtime)].map { Date().timeIntervalSince($0) < askAgainAfter } ?? false }
    }

    /// Lets every runtime be asked again now rather than after its minute.
    static func askAgain() { lock.withLock { unanswered = [:] } }

    /// Why this runtime's engine can't run on this Mac, in its own words ("Splash needs Apple GPU family 9 or newer
    /// (M3 or later) on macOS 26.4 or newer; this Mac has …"), from its device check (`splash device-check`), the
    /// rule its launcher applies before any download. Nil when it can, and for an engine without that check (an
    /// older Splash, or none found), whose family report then decides. Asked until it answers, once per runtime version.
    static func deviceProblem(of runtime: Runtime) -> String? {
        let key = key(runtime)
        if let cached = lock.withLock({ deviceChecks[key] }) { return cached }
        guard let engine = runtime.engine, !silent(runtime) else { return nil }
        guard let result = try? Kapitsa.runSync(engine.path, ["device-check"], env: environment(), timeout: 30) else {
            lock.withLock { unanswered[key] = Date() }
            return nil
        }
        let problem = deviceProblem(exit: result.code, output: result.output)
        lock.withLock { deviceChecks[key] = problem }
        return problem
    }

    /// What a device check's exit and output say: nil when it passed or the engine doesn't know the check
    /// (EX_USAGE, 64), else its error line, or a plain reason when it gave none.
    static func deviceProblem(exit: Int32, output: String) -> String? {
        guard exit != 0, exit != 64 else { return nil }
        let line = output.split(whereSeparator: \.isNewline).map(String.init).first { $0.hasPrefix("error: ") }
        return line.map { String($0.dropFirst("error: ".count)) } ?? "This Splash’s engine doesn’t run on this Mac."
    }
    private static var found: Runtime?

    /// The runtime last found (`findRuntime`), for starting a model or a download without searching again.
    static var runtime: Runtime? { lock.lock(); defer { lock.unlock() }; return found }

    /// The families this runtime serves, by name: its own report (`install/families.py`, which the Splash app reads
    /// too), which runs its engine's `families` command and loads no model. Empty when the engine can't run here.
    /// Asked until it answers, then kept for that runtime version.
    static func families(of runtime: Runtime) -> [String: Family] {
        let key = key(runtime)
        if let cached = lock.withLock({ reports[key] }) { return cached }
        // The report doesn't check the Mac: a Splash that needs an M3 lists its families on an M1 too.
        guard deviceProblem(of: runtime) == nil, !silent(runtime) else { return [:] }
        guard let result = try? Kapitsa.runSync(runtime.python.path, ["-u", runtime.familyReport.path], env: environment(), timeout: 30) else {
            lock.withLock { unanswered[key] = Date() }
            return [:]
        }
        guard result.code == 0, let start = result.output.firstIndex(of: "{"),
              let object = try? JSONSerialization.jsonObject(with: Data(result.output[start...].utf8)) as? [String: [String: Any]] else { return [:] }
        let options = serveOptions(of: runtime)
        var families: [String: Family] = [:]
        for (name, facts) in object {
            if let family = Family.reported(facts, takesLoops: options.contains("--loop-adapter")) { families[name] = family }
        }
        // Kept only when every part of it was answered.
        if !options.isEmpty, !families.isEmpty { lock.withLock { reports[key] = families } }
        return families
    }

    /// Runs a process to its end, reading what it writes while it runs: a pipe holds only about 64 KB, and a
    /// process that fills it waits for a reader and never exits. Its exit status (nil when it couldn't start) and
    /// what it wrote to standard output and error.
    nonisolated static func collect(_ process: Process) async -> (status: Int32?, output: String) {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                do { try process.run() } catch {
                    continuation.resume(returning: (nil, "error: \(error.localizedDescription)"))
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }

    /// The environment Splash runs in: the login shell's PATH, and no bytecode written into a signed app.
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Kapitsa.loginPath
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        // Splash's downloads go to the folder chosen in Settings › Storage, if one is.
        if let cache = SplashStorage.custom {
            try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            env["HF_HUB_CACHE"] = cache.path
            SplashStorage.tidy(cache)
        }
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
        guard let runtime = findRuntime() else { return [] }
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
        if let target = files.first(where: { $0.key.hasPrefix("target/") })?.value["path"] as? String {
            row.filesRoot = SplashStorage.place(of: target)?.root.path ?? ""
        }
        let draft = (record["sources"] as? [String: Any]).flatMap { $0["draft"] as? [String: Any] }?["repo"] as? String
        if files.keys.contains(where: { $0.hasPrefix("draft/") }) {
            row.drafter = url.appendingPathComponent("draft").path
            row.engineDraft = draft ?? ""
        }
        // Splash reads the files where the Hugging Face cache keeps them; one that's gone (a pruned cache) means
        // Splash has to download it again (Discover › Splash does it with Splash's installer).
        let missing = files.values.compactMap { $0["path"] as? String }.filter { !fm.fileExists(atPath: $0) }
        guard missing.isEmpty else {
            row.status = .incomplete
            // Files on a drive that isn't connected or can't be read are still there: nothing to download again.
            if let trouble = DriveTrouble.of(missing).first {
                row.drive = trouble
                row.reason = "Its files are on \(trouble.name). " + trouble.summary + " " + trouble.advice
            } else {
                row.reason = "Some of its files are no longer in the Hugging Face cache. Download it again in Discover › Splash."
            }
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
        row.loops = family.loops
        row.fourBitKV = family.kvFormats.contains(Splash.fourBitKV)
        let presets = ModelScanner.contexts.filter { $0.1 <= family.contextTokens }
        row.contexts = presets.map(\.0) + (presets.last?.1 == family.contextTokens ? [] : ["max"])
        // Splash keeps its KV cache in 8 bits by default, half of the 16 the config-based estimate assumes.
        if let config = (try? Data(contentsOf: url.appendingPathComponent("config.json"))).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
            let text = (config["text_config"] as? [String: Any]) ?? config
            row.kvBytesPerToken = ModelScanner.kvBytesPerToken(text).map { max(1, $0 / 2) }
        }
        return row
    }

    /// The arguments of `splash serve` for a model, after the launcher. "max" context leaves it to Splash: the
    /// model's native window when memory holds it. `options`: what this Splash's serve takes (`serveOptions`); an
    /// option it lacks is left out, so an older Splash still starts.
    static func serveArguments(_ model: LocalModel, _ settings: ServeSettings, options: Set<String>) -> [String] {
        var arguments = ["serve", "--model", model.engineModel, "--offline", "--port", String(settings.port),
                         "--served-model-name", settings.apiId, "--served-model-name", ServeSettings.anyModel,
                         "--announce-served-name", "--no-webui",
                         "--max-cache-disk", settings.diskCache]
        if let tokens = settings.contextTokens { arguments += ["--max-context", String(tokens)] }
        if let budget = settings.memoryBudgetGB { arguments += ["--max-memory", "\(Int(budget * 1024))M"] }
        if let concurrent = settings.concurrent { arguments += ["--max-concurrent-requests", String(concurrent)] }
        if !settings.apiKey.isEmpty { arguments += ["--api-key", settings.apiKey] }
        if let adapter = settings.loopAdapter { arguments += ["--loop-adapter", adapter] }
        if settings.gpuShare < 100, options.contains("--gpu-share") { arguments += ["--gpu-share", String(settings.gpuShare)] }
        if let lora = settings.lora, options.contains("--lora") { arguments += ["--lora", lora] }
        if settings.lighterWeights, options.contains("--weights") { arguments += ["--weights", "auto"] }
        if settings.persistentCache, options.contains("--persistent-cache") { arguments.append("--persistent-cache") }
        if let idle = settings.idleRelease, options.contains("--idle-release") { arguments += ["--idle-release", idle] }
        if let format = settings.kvFormat, options.contains("--kv-format") { arguments += ["--kv-format", format] }
        if let strict = settings.strictThinking, options.contains("--strict-thinking") { arguments += ["--strict-thinking", strict] }
        return arguments
    }

    private static var agentLists: [String: [(id: String, name: String)]] = [:]
    private static var serveOptionLists: [String: Set<String>] = [:]

    /// The options this runtime's `splash serve` takes, from its own help, so an option is passed only to a Splash
    /// that has it. Asked once per runtime version; empty when the help can't be read.
    static func serveOptions(of runtime: Runtime) -> Set<String> {
        let key = runtime.root.path + "@" + runtime.version
        lock.lock()
        if let cached = serveOptionLists[key] { lock.unlock(); return cached }
        lock.unlock()
        guard let help = try? Kapitsa.runSync(runtime.python.path, ["-u", runtime.launcher.path, "serve", "--help"], env: environment(), timeout: 30).output
        else { return [] }
        let options = Set(help.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-") })
            .filter { $0.hasPrefix("--") && $0.count > 2 }.map(String.init))
        guard !options.isEmpty else { return [] }
        lock.lock(); serveOptionLists[key] = options; serveDefaultLists[key] = defaults(inHelp: help); lock.unlock()
        return options
    }

    private static var serveDefaultLists: [String: [String: String]] = [:]

    /// The defaults this runtime's `splash serve` names in its help, by option ("--idle-release": "10m").
    static func serveDefaults(of runtime: Runtime) -> [String: String] {
        _ = serveOptions(of: runtime)
        lock.lock(); defer { lock.unlock() }
        return serveDefaultLists[runtime.root.path + "@" + runtime.version] ?? [:]
    }

    /// Each option's "(default: …)" in argparse's help: an option's paragraph starts on a line that begins with it
    /// and runs to the next such line.
    static func defaults(inHelp help: String) -> [String: String] {
        var found: [String: String] = [:], option: String?, paragraph = ""
        func close() {
            guard let option, let start = paragraph.range(of: "(default: ") else { return }
            let rest = paragraph[start.upperBound...]
            guard let end = rest.firstIndex(of: ")") else { return }
            found[option] = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
        }
        for line in help.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("--"), line.hasPrefix("  ") {
                close()
                option = String(text.prefix { !$0.isWhitespace && $0 != "," })
                paragraph = String(text.dropFirst(option?.count ?? 0))
            } else if text.hasPrefix("-") || (!line.hasPrefix(" ") && !text.isEmpty) {
                close(); option = nil; paragraph = ""
            } else {
                paragraph += " " + text
            }
        }
        close()
        return found
    }

    /// The agents this runtime's launcher connects, from its own help. Asked once per runtime version.
    static func agents(of runtime: Runtime) -> [(id: String, name: String)]? {
        let key = runtime.root.path + "@" + runtime.version
        lock.lock()
        if let cached = agentLists[key] { lock.unlock(); return cached }
        lock.unlock()
        guard let help = try? Kapitsa.runSync(runtime.python.path, ["-u", runtime.launcher.path, "--help"], env: environment(), timeout: 30).output else { return nil }
        let list = agents(inHelp: help).map { (id: $0, name: $0) }
        guard !list.isEmpty else { return nil }
        lock.lock(); agentLists[key] = list; lock.unlock()
        return list
    }

    /// The commands that start an agent, in the help's order. Its usage lists every command,
    /// `{list,remove,serve,claude,opencode,…}`, on a line of its own when they are many; an agent's is described as
    /// "connect claude to the running server". Should that wording change, all but Splash's own commands count.
    static func agents(inHelp help: String) -> [String] {
        let text = help.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard text.hasPrefix("usage:") || text.contains(" usage:"),
              let open = text.firstIndex(of: "{"), let close = text[open...].firstIndex(of: "}") else { return [] }
        let commands = text[text.index(after: open)..<close].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let described = commands.filter { text.contains(" \($0) connect \($0) to ") }
        return described.isEmpty ? commands.filter { !["serve", "list", "remove"].contains($0) } : described
    }

    /// What the running server reports once it's ready (`/status`): the context it serves and the memory it holds.
    static func servedStatus(port: Int, apiKey: String, logStart: UInt64?) async -> ServedStatus {
        guard let url = URL(string: "http://127.0.0.1:\(port)/status") else { return ServedStatus() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ServedStatus() }
        let memory = object["memory_actual"] as? [String: Any]
        let bytes = memory?["allocated_bytes"] as? Int
        return ServedStatus(usableContext: object["maximum_context_tokens"] as? Int,
                            allocated: bytes.map { String(format: "%.1f GB", Double($0) / 1_073_741_824) },
                            allocatedBytes: bytes.map(Int64.init),
                            residentTokens: residentTokens(port: port, from: logStart),
                            peakBytes: (memory?["peak_bytes"] as? Int).map(Int64.init))
    }

    /// The tokens of context Splash said, as this run began, it can keep in memory; it keeps the rest of a longer
    /// conversation on the SSD. Its line: "Long requests keep their KV on the SSD cache: … resident 1007601, …".
    /// Only lines from `start` on count: the log keeps earlier runs, often of other models, above this one's.
    static func residentTokens(port: Int, from start: UInt64?) -> Int? {
        let log = AppPaths.folder("logs").appendingPathComponent("splash-\(port).log")
        guard let handle = try? FileHandle(forReadingFrom: log) else { return nil }
        defer { try? handle.close() }
        // The line comes a few lines before "Ready", which is the end of the file when this runs.
        let end = (try? handle.seekToEnd()) ?? 0
        let from = max(start ?? 0, end > 65_536 ? end - 65_536 : 0)
        guard from < end else { return nil }
        try? handle.seek(toOffset: from)
        guard let text = (try? handle.readToEnd()).flatMap({ String(decoding: $0, as: UTF8.self) }),
              let line = text.split(separator: "\n").last(where: { $0.contains("keep their KV on the SSD") }),
              let range = line.range(of: "resident ") else { return nil }
        let digits = line[range.upperBound...].prefix { $0.isNumber }
        return Int(digits).flatMap { $0 > 0 ? $0 : nil }
    }
}

/// Splash as an engine (Engines.swift): the models Splash installed, run with the Splash runtime on this Mac.
struct SplashEngine: EngineDriver {
    var engine: Engine { .splash }
    var name: String { "Splash" }
    var features: EngineFeatures { [.recordsVision] }
    var tint: Color { .teal }
    var owner: String { "splash" }
    /// Splash's /health answers while its engine still loads; /ready answers once it serves.
    var readiness: (path: String, status: String) { ("ready", "ready") }
    var statsSource: String { "Figures come from Splash’s log; the table lists finished requests." }

    func installedModels() -> [LocalModel] { Splash.installedModels() }
    var library: (path: String, title: String)? { (Splash.library, "Splash") }

    /// A Splash installation names its repository: "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M".
    func modelPage(_ model: LocalModel) -> URL? {
        guard let repo = model.engineModel.split(separator: ":").first, repo.contains("/") else { return nil }
        return URL(string: "https://huggingface.co/\(repo)")
    }

    /// What Splash recorded of the model's reasoning when it installed it (model.json): the efforts its template
    /// renders differently. None when it records none, which a request's effort then doesn't change.
    func thinking(of model: LocalModel) -> ThinkingOptions? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: model.path).appendingPathComponent("model.json")),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reasoning = record["reasoning"] as? [String: Any],
              let efforts = reasoning["efforts"] as? [String], !efforts.isEmpty else { return nil }
        return ThinkingOptions(levels: efforts.filter { $0 != Thinking.off })
    }

    private func runtime() throws -> Splash.Runtime {
        guard let runtime = Splash.runtime ?? Splash.findRuntime() else {
            throw Kapitsa.Failure(errorDescription: "Splash isn’t installed on this Mac anymore. Install it from Discover › Splash, then refresh the Library.")
        }
        return runtime
    }

    /// Splash prints its log; Nearloop keeps it in a log of its own, which it reads as it reads Kapitsa's.
    func launch(_ model: LocalModel, _ settings: ServeSettings) throws -> ServeLaunch {
        let runtime = try runtime()
        let options = Splash.serveOptions(of: runtime)
        return ServeLaunch(executable: runtime.python,
                           arguments: ["-u", runtime.launcher.path] + Splash.serveArguments(model, settings, options: options),
                           environment: Splash.environment(),
                           log: AppPaths.folder("logs").appendingPathComponent("splash-\(settings.port).log"),
                           writesOwnLog: false, dashboard: false, note: Splash.unreadOptionsNote(settings, options: options))
    }

    /// The options this Splash's serve takes, asked of it (a Python start) away from the main thread: `launch` then
    /// finds them known.
    func prepare() async {
        guard let runtime = try? runtime() else { return }
        _ = await Task.detached(priority: .userInitiated) { Splash.serveOptions(of: runtime) }.value
    }

    func servedStatus(port: Int, apiKey: String, logStart: UInt64?) async -> ServedStatus {
        await Splash.servedStatus(port: port, apiKey: apiKey, logStart: logStart)
    }

    /// Splash's line for a finished request: "2026-12-31 12:04:31 Done · request 3 · input 1,234 · cached 0 · output 56 · TTFT 0.4s · 41.2 tok/s · 3.1 tok/cycle".
    /// Before 1.9.3 it began with the time alone.
    private static let request = LogStats.regex(#"^(?:\d{4}-\d\d-\d\d )?\d\d:\d\d:\d\d (Done|Cancelled)(?: · request \d+)? · input ([\d,]+) · cached ([\d,]+)(?: · deduplicated [\d,]+)? · output ([\d,]+)(?: · tools \S*)?(?: · TTFT ([\d.]+)s)?(?: · ([\d.]+) tok/s)?"#)
    private static let cycle = LogStats.regex(#"([\d.]+) tok/cycle"#)

    /// Its speed is the stream's after the first token, which TTFT covers. Context and memory come from /status.
    func read(_ line: String, into stats: inout LogStats) -> FinishedRequest? {
        // Splash frees the weights after its idle wait (--idle-release) or when asked, and reads them back for the
        // next request.
        if line.contains("Weights released ") { stats.weightsReleased = true; return nil }
        if line.contains("Weights restored in ") || line.contains("Weights loaded in ") { stats.weightsReleased = false; return nil }
        guard let g = LogStats.groups(Self.request, line) else { return nil }
        let number = { (text: String) in Int(text.replacingOccurrences(of: ",", with: "")) ?? 0 }
        let output = number(g[3]), speed = Double(g[5]) ?? 0
        return FinishedRequest(prompt: number(g[1]), cached: number(g[2]), prefillMs: Double(g[4]).map { $0 * 1000 }, output: output,
                               decodeMs: speed > 0 ? Double(max(0, output - 1)) / speed * 1000 : 0, tokensPerSecond: speed,
                               finish: g[0].lowercased(), draftYield: LogStats.groups(Self.cycle, line).flatMap { Double($0[0]) })
    }

    func readAgents() -> [(id: String, name: String)]? {
        guard let runtime = Splash.runtime ?? Splash.findRuntime() else { return nil }
        return Splash.agents(of: runtime)
    }

    /// `splash <agent> --port P`, which connects the agent to Splash's server and starts it; the key goes in
    /// SPLASH_API_KEY, where Splash's launcher reads it.
    func agentLaunch(_ agent: String, port: Int, apiKey: String, arguments: [String]) throws -> AgentLaunch {
        let runtime = try runtime()
        var command = [runtime.python.path, "-u", runtime.launcher.path, agent, "--port", String(port)]
        if !arguments.isEmpty { command += ["--"] + arguments }
        var environment = [("PYTHONDONTWRITEBYTECODE", "1")]
        if !apiKey.isEmpty { environment.append(("SPLASH_API_KEY", apiKey)) }
        return AgentLaunch(command: command, environment: environment)
    }
}

/// An unofficial build of Splash for M1 and M2 Macs (github.com/paperniuk/splash), whose GPUs official Splash
/// doesn't run on. Nearloop never downloads it: it uses one the user installed with its own installer (the
/// `splash-m1` command and its folder in Application Support) or its own app, as the official Splash's are found.
/// It runs the same models and keeps them in the same place as official Splash. Nearloop doesn't update it.
enum SplashPort {
    /// Its app's identity, apart from the official app's.
    static let appIdentifier = "io.github.paperniuk.splash-m1"
    /// The command its installer writes.
    static let command = "splash-m1"
    /// Where it's published, with how to install it.
    static let repository = "paperniuk/splash"
    static var page: URL { URL(string: "https://github.com/\(repository)")! }
    /// Its own install line, which always gets its newest release. Nearloop shows it and never runs it.
    static var installLine: String { "curl -fsSL https://github.com/\(repository)/releases/latest/download/install-m1.sh | sh" }

    /// Whether its latest release runs on this Mac's GPU, as far as is known.
    enum Fit: Equatable {
        case unasked, runs, refuses
        /// GitHub couldn't be read just now, which says nothing about the Mac.
        case unread
    }

    /// Asks its latest release, by its own device rules, which are read as Splash's are.
    static func fit() async -> Fit {
        guard let latest = try? await SplashUpdate.latest(of: repository) else { return .unread }
        return fit(required: await SplashInstall.requiredGPUFamily(of: latest), gpu: SplashInstall.thisGPU())
    }

    static func fit(required: Int?, gpu: SplashInstall.GPU?) -> Fit {
        guard let required else { return .unread }
        return gpu.map { $0.family >= required } == true ? .runs : .refuses
    }

    /// Whether this build may help where a Splash can't run: its engine names the rule it applied, a GPU too old for
    /// it rather than macOS, and it isn't this build already.
    static func mayHelp(_ problem: String?, of runtime: Splash.Runtime? = nil) -> Bool {
        guard problem?.contains("gpu_family") == true else { return false }
        return runtime.map { SplashUpdate.install(of: $0) != .port } ?? true
    }

    /// Its versions' folders, with `current` naming the one in use: ~/Library/Application Support/Splash-M1.
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Splash-M1")
    }

    /// Its releases are numbered after the Splash they port: "1.8.2-m1", "1.8.2-m1.1".
    static func isPort(version: String) -> Bool {
        version.range(of: #"^\d+\.\d+\.\d+-m1(\.\d+)?$"#, options: .regularExpression) != nil
    }

    /// Its runtime folders: its app's, its install folder's `current`, and the one each `splash-m1` command runs
    /// (its installer can put the folder elsewhere, and names it in the command).
    static func runtimeFolders(commandFolders: [String]) -> [URL] {
        var folders = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: appIdentifier)
            .filter { !$0.path.contains("/.Trash/") && !$0.path.contains("/.Trashes/") }
            .flatMap { [$0.appendingPathComponent(Splash.appRuntime)] + Splash.otherAppRuntimes($0) }
        folders.append(folder.appendingPathComponent("current").resolvingSymlinksInPath())
        for path in commandFolders {
            let script = URL(fileURLWithPath: path).appendingPathComponent(command)
            guard FileManager.default.isExecutableFile(atPath: script.path),
                  let text = try? String(contentsOf: script, encoding: .utf8), let root = root(inCommand: text) else { continue }
            folders.append(URL(fileURLWithPath: root).resolvingSymlinksInPath())
        }
        return folders
    }

    /// The runtime folder a `splash-m1` command runs: `exec "<folder>/python/bin/python3" …`.
    static func root(inCommand text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.trimmingCharacters(in: .whitespaces)
            guard words.hasPrefix("exec "), let open = words.firstIndex(of: "\"") else { continue }
            let rest = words[words.index(after: open)...]
            guard let close = rest.firstIndex(of: "\""), case let python = String(rest[..<close]),
                  python.hasSuffix("/python/bin/python3") else { continue }
            return String(python.dropLast("/python/bin/python3".count))
        }
        return nil
    }
}
