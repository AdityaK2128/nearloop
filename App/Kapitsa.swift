import Darwin
import Foundation
import SwiftUI

enum AppPaths {
    static let support: URL = {
        #if NEARLOOP_TESTS
        // The tests (scripts/test.sh) never touch the app's own data: theirs is a folder made for the run.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-tests-\(getpid())")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Nearloop")
        // Data from before the app was renamed (verification records, benchmarks, launchers) moves over once.
        let legacy = base.appendingPathComponent("Kapitsa Library")
        if !FileManager.default.fileExists(atPath: url.path), FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.moveItem(at: legacy, to: url)
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
        #endif
    }()
    static func folder(_ name: String) -> URL {
        let url = support.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// UserDefaults keys shared with the Settings view's @AppStorage.
enum Prefs {
    static let defaults: UserDefaults = {
        let defaults = UserDefaults.standard
        // Settings from before the app was renamed, kept under the old bundle ID, carry over once. (The tests run
        // with settings of their own: the test program's, which start empty.)
        #if !NEARLOOP_TESTS
        if !defaults.bool(forKey: "migratedFromKapitsaLibrary") {
            defaults.set(true, forKey: "migratedFromKapitsaLibrary")
            for (key, value) in defaults.persistentDomain(forName: "com.adityak2128.kapitsa-library") ?? [:]
            where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        #endif
        return defaults
    }()
    static var port: Int { let v = defaults.integer(forKey: "port"); return (1024...65535).contains(v) ? v : 8000 }
    /// Requests Kapitsa serves at once; nil lets Kapitsa choose (up to 4, as memory allows). Unset means 1.
    static var slots: Int? {
        guard let value = defaults.object(forKey: "slots") as? Int else { return 1 }
        return value == 0 ? nil : max(1, value)
    }
    /// Folders Kapitsa refused to load (a `fatal:` while loading, such as a missing tensor), by model path: the
    /// message, the engine that refused (ModelScanner.engineKey) and the folder as it was (ModelScanner.stamp). The
    /// scan shows such a folder as Unsupported with that message until the folder or the engine changes.
    static var loadRefusals: [String: [String: String]] {
        get { (defaults.dictionary(forKey: "loadRefusals") as? [String: [String: String]]) ?? [:] }
        set { defaults.set(newValue, forKey: "loadRefusals") }
    }
    /// KV-cache bytes per token Kapitsa reported when each model last loaded, by model path.
    /// The memory an engine that reports it (Splash) allocates for each model, in bytes: the median of its recent
    /// loads (`measurementHistory`), so one load that found more or less memory free doesn't move every estimate.
    static var allocatedMeasured: [String: Int64] {
        get { ((defaults.dictionary(forKey: "allocatedBytes") as? [String: NSNumber]) ?? [:]).mapValues(\.int64Value) }
        set { defaults.set(newValue.mapValues { NSNumber(value: $0) }, forKey: "allocatedBytes") }
    }
    /// Tokens of context the engine says it can keep in memory for each model: the median of its recent loads.
    static var residentMeasured: [String: Int] {
        get { (defaults.dictionary(forKey: "residentTokens") as? [String: Int]) ?? [:] }
        set { defaults.set(newValue, forKey: "residentTokens") }
    }
    struct Measurements: Codable, Equatable { var allocated: [Int64] = []; var resident: [Int] = [] }
    /// What each model's recent loads measured, latest last, by the same keys as `allocatedMeasured`.
    static var measurementHistory: [String: Measurements] {
        get { defaults.data(forKey: "measurementHistory").flatMap { try? JSONDecoder().decode([String: Measurements].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "measurementHistory") }
    }
    struct FamilyMeasurement: Codable { let path: String; let name: String; let size: Int64; let allocated: Int64; var resident: Int? }
    /// The latest such measurement of each model (family and format), for its other builds.
    static var familyMeasured: [String: FamilyMeasurement] {
        get { defaults.data(forKey: "familyAllocated").flatMap { try? JSONDecoder().decode([String: FamilyMeasurement].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "familyAllocated") }
    }
    static var kvMeasured: [String: Int] {
        get { (defaults.dictionary(forKey: "kvBytesPerToken") as? [String: Int]) ?? [:] }
        set { defaults.set(newValue, forKey: "kvBytesPerToken") }
    }
    /// Agents' first-request sizes seen on this Mac, by agent id.
    static var agentPrompts: [String: Int] {
        get { (defaults.dictionary(forKey: "agentPromptTokens") as? [String: Int]) ?? [:] }
        set { defaults.set(newValue, forKey: "agentPromptTokens") }
    }
    /// Agents the user added on the Agents page.
    static var customAgents: [CustomAgent] {
        get { defaults.data(forKey: "customAgents").flatMap { try? JSONDecoder().decode([CustomAgent].self, from: $0) } ?? [] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "customAgents") }
    }
    /// Settings › Images: describe images with the vision sidecar for models that can't read them.
    static var imageSidecar: Bool {
        get { defaults.bool(forKey: "imageSidecar") }
        set { defaults.set(newValue, forKey: "imageSidecar") }
    }
    /// Whether each model read images when it last ran here, by model path: from the engine's log ("images on" at
    /// engine ready; "left out: this model can't read images" on a request).
    static var modelReadsImages: [String: Bool] {
        get { (defaults.dictionary(forKey: "modelReadsImages") as? [String: Bool]) ?? [:] }
        set { defaults.set(newValue, forKey: "modelReadsImages") }
    }
    static var diskCache: String { defaults.string(forKey: "diskCache").flatMap { $0.isEmpty ? nil : $0 } ?? "auto" }
    static var shareOnNetwork: Bool { defaults.bool(forKey: "shareOnNetwork") }
    static var terminal: String { defaults.string(forKey: "terminalApp") ?? "terminal" }
    static var runtimeFolder: String? { defaults.string(forKey: "runtimeFolder").flatMap { $0.isEmpty ? nil : $0 } }
    /// The kapitsa executable chosen in Settings › Engine; nil runs the copy bundled in the app.
    static var engine: String? { defaults.string(forKey: "enginePath").flatMap { $0.isEmpty ? nil : $0 } }
    /// The agents' instruction files Nearloop made itself for the image_tool line (Settings › Images), so that
    /// only those are removed again; a file that was there already is never deleted.
    static var imageToolCreated: [String] {
        get { defaults.stringArray(forKey: "imageToolCreated") ?? [] }
        set { defaults.set(newValue, forKey: "imageToolCreated") }
    }
    /// Kapitsa's fast profile (docs/profiles.md): the speedups that move outputs no more than the fastest other engine
    /// does, for the Macs and models each one targets. Off: precise, the exact outputs.
    static var fastProfile: Bool { defaults.bool(forKey: "fastProfile") }
    static var libraries: [String] {
        get { defaults.stringArray(forKey: "libraryFolders") ?? [] }
        set { defaults.set(newValue, forKey: "libraryFolders") }
    }
    /// Cap Kapitsa's GPU memory at what is free less a margin, so loading never causes swapping.
    static var protectMemory: Bool { defaults.object(forKey: "protectMemory") as? Bool ?? true }
    static var memoryMargin: Double { let v = defaults.double(forKey: "memoryMargin"); return v > 0 ? v : 2 }
    static var apiKey: String { defaults.string(forKey: "apiKey") ?? "" }
    /// The thinking level Home sets for each model, by model path ("auto" when unset: each app's own).
    static func thinking(for model: LocalModel) -> String {
        (defaults.dictionary(forKey: "thinkingByModel") as? [String: String])?[model.path] ?? Thinking.auto
    }
    static func setThinking(_ level: String, for model: LocalModel) {
        var byModel = defaults.dictionary(forKey: "thinkingByModel") as? [String: String] ?? [:]
        byModel[model.path] = level == Thinking.auto ? nil : level
        defaults.set(byModel, forKey: "thinkingByModel")
    }
    /// The loop adapter a model loads with (Home › Loop), by model path; nil for none, for a model that can't run
    /// one, for a folder that no longer holds the adapter, and while Experimental features are hidden (Loop is one).
    static func loopAdapter(for model: LocalModel) -> LoopAdapter? {
        guard model.loops, defaults.bool(forKey: Page.experimentalKey), let folder = (defaults.dictionary(forKey: "loopAdapterByModel") as? [String: String])?[model.path]
        else { return nil }
        return LoopAdapter.read(folder)
    }
    static func setLoopAdapter(_ folder: String?, for model: LocalModel) {
        var byModel = defaults.dictionary(forKey: "loopAdapterByModel") as? [String: String] ?? [:]
        byModel[model.path] = folder
        defaults.set(byModel, forKey: "loopAdapterByModel")
        if let folder { recentLoopAdapters = [folder] + recentLoopAdapters.filter { $0 != folder } }
    }
    /// Adapter folders chosen before, newest first, to pick again without browsing.
    static var recentLoopAdapters: [String] {
        get { Array((defaults.stringArray(forKey: "recentLoopAdapters") ?? []).prefix(5)) }
        set { defaults.set(Array(newValue.prefix(5)), forKey: "recentLoopAdapters") }
    }
    /// Settings › Server: a request naming another model in the Library loads it. On unless turned off.
    static var loadOnRequest: Bool { defaults.object(forKey: "loadOnRequest") as? Bool ?? true }
    /// Settings › Server: an engine that crashes or stops working is started again with the same model and port
    /// (`RecoveryPolicy`). On unless turned off.
    static var restartEngine: Bool { defaults.object(forKey: "restartEngine") as? Bool ?? true }
    /// Tool calls a model gets slightly wrong are mended on their way to apps (`ToolCallMender`).
    static var repairToolCalls: Bool { defaults.object(forKey: "repairToolCalls") as? Bool ?? true }
    /// Settings › Server: no idle sleep while a model is loaded. Until it is set, on when the server is shared.
    static var keepAwake: Bool { defaults.object(forKey: "keepAwake") as? Bool ?? shareOnNetwork }
    static var autoStart: Bool { defaults.bool(forKey: "autoStartLastModel") }
    /// On unless turned off in Settings › General.
    static var checkForUpdates: Bool { defaults.object(forKey: "checkForUpdates") as? Bool ?? true }
    /// Settings › Engine › Splash: a newer Splash installs by itself when Splash is idle. On unless turned off.
    static var keepSplashUpdated: Bool { defaults.object(forKey: "keepSplashUpdated") as? Bool ?? true }
    static var lastModel: String? {
        get { defaults.string(forKey: "lastModelPath") }
        set { defaults.set(newValue, forKey: "lastModelPath") }
    }
    static var lastContext: String {
        get { defaults.string(forKey: "lastContext") ?? "64k" }
        set { defaults.set(newValue, forKey: "lastContext") }
    }
    /// The context each model was last loaded with, by model path.
    static var contextByModel: [String: String] {
        get { defaults.dictionary(forKey: "contextByModel") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "contextByModel") }
    }
    /// The context a model loads with when none is picked: the one it was last loaded with, else 64K, which coding
    /// agents need, when the model offers it, else its largest preset. Never another model's: a small model's 8K
    /// must not carry over to a large one.
    static func context(for model: LocalModel) -> String {
        if let last = contextByModel[model.path], model.accepts(last) { return last }
        return model.contexts.contains("64k") ? "64k" : model.largestPreset
    }
    /// Picks the context a model loads with next, without loading it.
    static func choose(context: String, for model: LocalModel) {
        var byModel = contextByModel
        byModel[model.path] = context
        contextByModel = byModel
    }
    static func remember(context: String, for model: LocalModel) {
        lastContext = context
        var byModel = contextByModel
        byModel[model.path] = context
        contextByModel = byModel
    }
    static var agentModel: String? {
        get { defaults.string(forKey: "agentModelPath").flatMap { $0.isEmpty ? nil : $0 } }
        set { defaults.set(newValue, forKey: "agentModelPath") }
    }
    static var recentProjects: [String] {
        get { (defaults.stringArray(forKey: "recentProjects") ?? []).filter { FileManager.default.fileExists(atPath: $0) } }
        set { defaults.set(Array(newValue.prefix(8)), forKey: "recentProjects") }
    }
    /// The model each engine last loaded or was chosen with, by engine ("kapitsa", "splash"), so switching engines on
    /// Home comes back to the model used with that one.
    static var lastModelByEngine: [String: String] {
        get { defaults.dictionary(forKey: "lastModelByEngine") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "lastModelByEngine") }
    }

    /// The model Load starts next, remembered for its engine too.
    static func choose(_ model: LocalModel) {
        lastModel = model.path
        var byEngine = lastModelByEngine
        byEngine[model.engine.rawValue] = model.path
        lastModelByEngine = byEngine
    }

    static func rememberProject(_ path: String) {
        recentProjects = [path] + recentProjects.filter { $0 != path }
    }

    /// Carries settings over from the 1.x launcher, which scanned one folder on one SSD.
    static func migrate() {
        guard !defaults.bool(forKey: "migratedV2") else { return }
        defaults.set(true, forKey: "migratedV2")
        guard let old = defaults.string(forKey: "modelsRoot"), FileManager.default.fileExists(atPath: old) else { return }
        if libraries.isEmpty { libraries = [old] }
        let runtime = URL(fileURLWithPath: old).appendingPathComponent("kapitsa-runtime").path
        if runtimeFolder == nil && FileManager.default.fileExists(atPath: runtime) {
            defaults.set(runtime, forKey: "runtimeFolder")
            defaults.set("8G", forKey: "diskCache")
        }
    }
}

enum Kapitsa {
    struct Failure: LocalizedError { let errorDescription: String? }

    /// The model types the engine in use says it runs, read from its own message ("Kapitsa runs the Qwen3.5 family
    /// (Qwen3.5, 3.6 and 3.8: qwen3_5, qwen3_5_moe), Qwen3.8-Flash-Next (qwen4_exp), …"), once per engine file. Nil
    /// when the engine carries no such message, and then `ModelScanner.isQwen` stands in.
    static var runnableTypes: Set<String>? {
        guard let binary else { return nil }
        let stamp = ((try? binary.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        let key = "\(binary.path)@\(stamp)"
        if let known = typesLock.withLock({ knownTypes[key] }) { return known }
        let found = (try? Data(contentsOf: binary, options: .alwaysMapped)).flatMap(runnableTypes(in:))
        typesLock.withLock { knownTypes[key] = .some(found) }
        return found
    }

    private static let typesLock = NSLock()
    nonisolated(unsafe) private static var knownTypes: [String: Set<String>?] = [:]

    /// The types in an engine's message: in each bracket, the names written like a model type (lowercase, with
    /// underscores). The engine says "Kapitsa runs the" in other places too (its chat page, other errors); those name
    /// no types, so every place is read and what they name is put together.
    static func runnableTypes(in engine: Data) -> Set<String>? {
        var types = Set<String>()
        let marker = Data("Kapitsa runs the ".utf8)
        var from = engine.startIndex
        while let start = engine.range(of: marker, in: from..<engine.endIndex) {
            let end = engine[start.upperBound...].firstIndex { $0 == 0 || $0 == 10 } ?? engine.endIndex
            types.formUnion(typeNames(in: String(decoding: engine[start.upperBound..<end], as: UTF8.self)))
            from = start.upperBound
        }
        return types.isEmpty ? nil : types
    }

    private static func typeNames(in sentence: String) -> Set<String> {
        var types = Set<String>()
        let bracket = try! NSRegularExpression(pattern: #"\(([^()]*)\)"#)
        for match in bracket.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) {
            let inside = String(sentence[Range(match.range(at: 1), in: sentence)!])
            // "Qwen3.5, 3.6 and 3.8: qwen3_5, qwen3_5_moe" names the types after the colon; "nemotron_h: Nemotron Nano"
            // before it. Either way the types are the parts written like one.
            for part in inside.split(whereSeparator: { ",:".contains($0) }) {
                let name = part.trimmingCharacters(in: .whitespaces)
                if name.range(of: #"^[a-z][a-z0-9]*(_[a-z0-9]+)*$"#, options: .regularExpression) != nil { types.insert(name) }
            }
        }
        return types
    }

    /// Whether the engine in use runs a model of this type (its `_text` form counts as the type).
    static func runs(_ type: String) -> Bool {
        guard let types = runnableTypes else { return ModelScanner.isQwen(type) }
        return types.contains(ModelScanner.familyType(type))
    }

    /// The kapitsa chosen in Settings › Engine (one installed with Homebrew, or built by the user), as long as it is
    /// usable; else the copy bundled in Contents/MacOS; else KAPITSA_BIN or an installed one (development builds).
    static var binary: URL? {
        if let chosen = chosenEngine { return chosen }
        if let bundled { return bundled }
        if let custom = ProcessInfo.processInfo.environment["KAPITSA_BIN"], FileManager.default.isExecutableFile(atPath: custom) {
            return URL(fileURLWithPath: custom)
        }
        return installed.first
    }

    /// The copy bundled in Contents/MacOS, when this build has one.
    static var bundled: URL? { Bundle.main.url(forAuxiliaryExecutable: "kapitsa") }

    /// The engine chosen in Settings › Engine while it can run: it exists, isn't being rebuilt this moment (a server
    /// started then would run a half-linked file), and isn't this app's own `kapitsa` command, which runs the engine
    /// chosen here and would start itself.
    static var chosenEngine: URL? {
        guard let chosen = Prefs.engine, FileManager.default.isExecutableFile(atPath: chosen) else { return nil }
        let url = URL(fileURLWithPath: chosen)
        if isCommand(url) || EngineSource.isBuilding(url) { return nil }
        return url
    }

    /// This app's `kapitsa` command, by whatever path or link it is reached: the script Nearloop writes, known by its
    /// marker, not by where it is. Kapitsa's own installer puts the real kapitsa in ~/.local/bin too (when
    /// /opt/homebrew/bin isn't writable), and that one is an engine like any other.
    static func isCommand(_ url: URL) -> Bool {
        let text = head(url)
        return text.hasPrefix("#!") && (text.contains(commandMarker) || text.contains(legacyCommandMarker))
    }

    /// The first bytes of a file (through any link), enough to tell a script and its marker from an executable.
    private static func head(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url.resolvingSymlinksInPath()) else { return "" }
        defer { try? handle.close() }
        return String(decoding: (try? handle.read(upToCount: 512)) ?? Data(), as: UTF8.self)
    }

    /// A kapitsa inside an app bundle (this Nearloop or another copy) changes only with that app: updating it in
    /// place would break the app's signature.
    static func insideApp(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().pathComponents.contains { $0.hasSuffix(".app") }
    }

    /// The kapitsa executables installed on this Mac: Homebrew's, /usr/local's and any on the login shell's PATH,
    /// one per real file, leaving out the bundled copy and the app's own `kapitsa` command (a kapitsa that Kapitsa's
    /// installer put in ~/.local/bin is listed: it is on loginPath).
    static var installed: [URL] {
        let fm = FileManager.default
        var seen = Set([bundled].compactMap { $0?.resolvingSymlinksInPath().path })
        var found: [URL] = []
        for folder in ["/opt/homebrew/bin", "/usr/local/bin"] + loginPath.split(separator: ":").map(String.init) {
            let url = URL(fileURLWithPath: folder).appendingPathComponent("kapitsa")
            guard fm.isExecutableFile(atPath: url.path), !isCommand(url),
                  seen.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
            found.append(url)
        }
        return found
    }

    static var home: URL {
        if let custom = Prefs.runtimeFolder { return URL(fileURLWithPath: custom) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/kapitsa")
    }
    static var downloads: URL { home.appendingPathComponent("models") }

    /// Kapitsa writes logs, downloads and caches under its data folder; a folder left behind by a `sudo` run
    /// (owned by root) makes it quit with "Permission denied". Explain that before starting anything.
    static func storageProblem() -> String? {
        let fm = FileManager.default
        let short = { (url: URL) in url.path.replacingOccurrences(of: fm.homeDirectoryForCurrentUser.path, with: "~") }
        for folder in [home, home.appendingPathComponent("logs"), home.appendingPathComponent("models")] where fm.fileExists(atPath: folder.path) {
            if !fm.isWritableFile(atPath: folder.path) {
                return "Kapitsa cannot write to \(short(folder)) because it is owned by another user. "
                    + "Run sudo chown -R $(whoami) \(short(home)) in Terminal, or choose a different data location in Settings › Storage."
            }
        }
        return nil
    }

    /// Kapitsa's terminal output without colour and screen-control codes, including fragments of
    /// codes split across two reads (e.g. "[?2026h").
    static func clean(_ line: String) -> String {
        line.replacingOccurrences(of: #"\x{1B}\[[0-9;?]*[A-Za-z]|\[\?[0-9;]+[hl]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// The line of Kapitsa's output that explains a failure, if any.
    static func reason(in lines: [String]) -> String? {
        let markers = ["fatal", "error", "permission denied", "can't", "can’t", "insufficient memory", "no such"]
        return lines.last { line in
            let lower = line.lowercased()
            return lower.hasPrefix("kapitsa:") || markers.contains(where: lower.contains)
        }?.replacingOccurrences(of: "[kapitsa] ", with: "")
    }

    private static let pathLock = NSLock()
    private static var cachedShellPath: String?

    /// The PATH the user's own terminal gets. Read once, and again after `refreshShellPath()`.
    static var shellPath: String {
        pathLock.lock()
        defer { pathLock.unlock() }
        if let cachedShellPath { return cachedShellPath }
        let path = readShellPath()
        cachedShellPath = path
        return path
    }

    /// Forgets the PATH, so an agent installed since the last read is found.
    static func refreshShellPath() {
        pathLock.lock()
        cachedShellPath = nil
        pathLock.unlock()
    }

    /// An app opened from Finder inherits only launchd's short PATH, and a login shell alone skips ~/.zshrc
    /// (or ~/.bashrc), where installers such as OpenCode's, Bun's and nvm's add their folders. So ask an
    /// interactive login shell, as a terminal window would; startup files may print banners, so markers pick
    /// the PATH out of whatever else is written.
    private static func readShellPath() -> String {
        let fallback = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let shell = ProcessInfo.processInfo.environment["SHELL"]
            .flatMap { ["zsh", "bash"].contains(URL(fileURLWithPath: $0).lastPathComponent) ? $0 : nil } ?? "/bin/zsh"
        let script = #"printf '%s' "__KL_PATH__${PATH}__KL_END__""#
        for (flags, timeout) in [("-ilc", 6.0), ("-lc", 4.0)] {
            guard let output = (try? runSync(shell, [flags, script], timeout: timeout))?.output,
                  let start = output.range(of: "__KL_PATH__"),
                  let end = output.range(of: "__KL_END__", range: start.upperBound..<output.endIndex) else { continue }
            let path = String(output[start.upperBound..<end.lowerBound])
            if !path.isEmpty { return path }
        }
        return fallback
    }

    /// The shell's PATH plus the usual install folders, so agents installed by npm, Homebrew, pipx or the
    /// OpenCode installer are found from the GUI.
    static var loginPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let extras = [home.appendingPathComponent(".local/bin").path, home.appendingPathComponent(".opencode/bin").path,
                      "/opt/homebrew/bin", "/usr/local/bin"]
        return (shellPath.split(separator: ":").map(String.init) + extras).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }.joined(separator: ":")
    }

    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = loginPath
        // A bundled binary must never replace itself inside the signed app, and a chosen one is updated by whoever
        // installed it (Homebrew, or the user's own build), not behind the app's back.
        env["KAPITSA_NO_AUTO_UPDATE"] = "1"
        // Every engine reads its profile from here (`kapitsa serve --profile` sets the same variable); an engine
        // without a fast member for this Mac and model runs precise either way.
        env["KAPITSA_PROFILE"] = Prefs.fastProfile ? "fast" : "precise"
        if let custom = Prefs.runtimeFolder {
            let root = URL(fileURLWithPath: custom)
            for name in ["tmp", "cache", "huggingface/hub"] {
                try? FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            env["KAPITSA_HOME"] = custom
            env["HF_HOME"] = root.appendingPathComponent("huggingface").path
            env["HF_HUB_CACHE"] = root.appendingPathComponent("huggingface/hub").path
            env["XDG_CACHE_HOME"] = root.appendingPathComponent("cache").path
            env["TMPDIR"] = root.appendingPathComponent("tmp").path
        }
        // APFS clones are impossible elsewhere; ask the importer for a real copy.
        if !isAPFS(home) { env["KAPITSA_IMPORT_COPY"] = "1" }
        return env
    }

    static func isAPFS(_ url: URL) -> Bool {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path) && probe.path != "/" { probe.deleteLastPathComponent() }
        var info = statfs()
        guard statfs(probe.path, &info) == 0 else { return true }
        let name = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return name == "apfs"
    }

    /// ExFAT and other non-Mac volumes keep "._" metadata files that Kapitsa would read as weights.
    /// Such folders are presented through a view of symbolic links to the real files only.
    static func loadPath(for path: String) -> String {
        let fm = FileManager.default
        let names = rawNames(path)
        guard names.contains(where: { $0.hasPrefix("._") }) else { return path }
        let view = AppPaths.folder("model-links")
            .appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent + "-" + ModelScanner.identity(path).prefix(8))
        try? fm.createDirectory(at: view, withIntermediateDirectories: true)
        let wanted = Set(names.filter { !$0.hasPrefix(".") })
        for name in wanted {
            let link = view.appendingPathComponent(name)
            let target = URL(fileURLWithPath: path).appendingPathComponent(name).path
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != target {
                try? fm.removeItem(at: link)
                try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            }
        }
        for name in (try? fm.contentsOfDirectory(atPath: view.path)) ?? [] where !wanted.contains(name) {
            try? fm.removeItem(at: view.appendingPathComponent(name))
        }
        return view.path
    }

    /// Directory entries as Kapitsa sees them; FileManager hides "._" AppleDouble files on ExFAT.
    static func rawNames(_ path: String) -> [String] {
        guard let directory = opendir(path) else { return [] }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    /// An always-clean view for `kapitsa bench`, with the paired drafter where Kapitsa looks for one (<model>/dflash2).
    static func benchView(for model: LocalModel) -> String {
        let fm = FileManager.default
        let view = AppPaths.folder("model-links/bench").appendingPathComponent(model.name + "-" + ModelScanner.identity(model.path).prefix(8))
        try? fm.createDirectory(at: view, withIntermediateDirectories: true)
        let wanted = Set(rawNames(model.path).filter { !$0.hasPrefix(".") })
        for name in (try? fm.contentsOfDirectory(atPath: view.path)) ?? [] where !wanted.contains(name) && name != "dflash2" {
            try? fm.removeItem(at: view.appendingPathComponent(name))
        }
        for name in wanted {
            let link = view.appendingPathComponent(name), target = model.path + "/" + name
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != target {
                try? fm.removeItem(at: link)
                try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
            }
        }
        let draft = view.appendingPathComponent("dflash2")
        if !wanted.contains("dflash2") {
            try? fm.removeItem(at: draft)
            if !model.drafter.isEmpty { try? fm.createSymbolicLink(atPath: draft.path, withDestinationPath: loadPath(for: model.drafter)) }
        }
        return view.path
    }

    /// `kapitsa` on the user's PATH, running the engine Nearloop uses with this app's storage settings.
    static var commandURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/kapitsa") }
    static let commandMarker = "# Installed by Nearloop"
    /// The marker the command carried before the app was renamed; such a command shows as outdated.
    static let legacyCommandMarker = "# Installed by Kapitsa Library"

    /// "missing", "installed", "outdated", "kapitsa" (Kapitsa itself, from its own installer, which has the same
    /// agent commands) or "foreign" (some other file Nearloop leaves alone).
    static var commandState: String {
        let path = commandURL.path
        guard FileManager.default.fileExists(atPath: path) else { return "missing" }
        if !isCommand(commandURL) {
            return !head(commandURL).hasPrefix("#!") && FileManager.default.isExecutableFile(atPath: path) ? "kapitsa" : "foreign"
        }
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        return text.contains(commandMarker) && text.contains(binary?.path ?? "\0") ? "installed" : "outdated"
    }

    static func installCommand() throws {
        guard let binary else { throw Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        switch commandState {
        case "kapitsa":
            throw Failure(errorDescription: "\(commandURL.path) is Kapitsa itself, from Kapitsa's installer, and already runs kapitsa claude and the other agents. Nearloop leaves it in place; to use it here as well, choose it in Settings › Engine.")
        case "foreign":
            throw Failure(errorDescription: "\(commandURL.path) already exists and was not installed by this app. Remove it first if you want this app's Kapitsa there.")
        default: break
        }
        var script = "#!/bin/zsh\n\(commandMarker). Runs the Kapitsa engine Nearloop uses.\n"
        script += "export KAPITSA_NO_AUTO_UPDATE=1\n"
        if let custom = Prefs.runtimeFolder { script += "export KAPITSA_HOME=\(Agents.quote(custom))\n" }
        script += "exec \(Agents.quote(binary.path)) \"$@\"\n"
        try FileManager.default.createDirectory(at: commandURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try script.write(to: commandURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: commandURL.path)
    }

    static func version() -> String {
        guard let binary else { return "Not found" }
        return version(of: binary) ?? "Not found"
    }

    /// What one kapitsa executable says it is ("kapitsa 0.2.39 (d387c2d)"), or nil when it doesn't run.
    static func version(of binary: URL) -> String? {
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              let result = try? runSync(binary.path, ["--version"], env: environment(), timeout: 10) else { return nil }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Whether the engine in use can be updated in place: an installed copy can (`brew upgrade` for a Homebrew install,
    /// Kapitsa's own updater otherwise); the copy bundled in the signed app cannot, it changes only with the app.
    static var updatable: Bool {
        guard let binary else { return false }
        return !insideApp(binary)
    }

    /// What `kapitsa update --check` says: a newer release is out, this one is the latest, or it could not tell.
    enum UpdateCheck: Equatable { case upToDate(String), available(String), unknown(String) }

    /// Asks github.com, through the engine itself, whether a newer release is out. Exit 0: up to date; 100: a newer
    /// release; anything else: no answer (offline, say). The first line of the engine's own words is kept for the UI.
    static func checkForUpdate() -> UpdateCheck {
        guard let binary else { return .unknown("Not found") }
        do {
            let result = try runSync(binary.path, ["update", "--check"], env: environment(), timeout: 30)
            let line = result.output.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            switch result.code {
            case 0: return .upToDate(line.isEmpty ? "Up to date" : line)
            case 100: return .available(line.isEmpty ? "A newer release is out" : line)
            default: return .unknown(line.isEmpty ? "Could not check (exit \(result.code))" : line)
            }
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    /// A Kapitsa that Homebrew installed: its binary lives in <prefix>/Cellar/kapitsa/<version>/bin/kapitsa, and the brew
    /// beside that Cellar updates it. The formula is homebrew/core's `kapitsa` or the tap's `nace-ai/tap/kapitsa`
    /// (INSTALL_RECEIPT.json names the tap), and a `--HEAD` install (version folder HEAD-<commit>) follows main.
    struct Homebrew: Equatable {
        let brew: String
        let formula: String
        let head: Bool
        var command: String { "brew upgrade " + (head ? "--fetch-HEAD " : "") + formula }
    }

    static func homebrew(_ binary: URL) -> Homebrew? {
        let path = binary.resolvingSymlinksInPath().path
        guard let cellar = path.range(of: "/Cellar/kapitsa/") else { return nil }
        let after = path[cellar.upperBound...]
        let versionFolder = after.range(of: "/").map { String(after[..<$0.lowerBound]) } ?? String(after)
        let receipt = String(path[..<cellar.upperBound]) + versionFolder + "/INSTALL_RECEIPT.json"
        let text = (try? String(contentsOfFile: receipt, encoding: .utf8)) ?? ""
        return Homebrew(brew: String(path[..<cellar.lowerBound]) + "/bin/brew",
                        formula: text.contains("\"homebrew/core\"") ? "kapitsa" : "nace-ai/tap/kapitsa",
                        head: versionFolder.hasPrefix("HEAD-"))
    }

    /// Updates an installed engine. A Homebrew install gets `brew upgrade` run here: Kapitsa's own `kapitsa update`
    /// only runs brew from a terminal and, through a pipe like this one, prints the command and exits 1. Any other
    /// installed copy runs `kapitsa update` (its signed download from GitHub). Minutes, not seconds.
    static func update() throws -> Output {
        guard let binary else { throw Failure(errorDescription: "Kapitsa engine not found.") }
        guard updatable else { throw Failure(errorDescription: "This kapitsa is inside an app and changes only with it.") }
        if let brew = homebrew(binary) {
            guard FileManager.default.isExecutableFile(atPath: brew.brew) else {
                throw Failure(errorDescription: "This Kapitsa is Homebrew's, and there is no \(brew.brew) to update it with.")
            }
            var env = environment()
            env["HOMEBREW_NO_ENV_HINTS"] = "1"
            env["HOMEBREW_NO_COLOR"] = "1"
            env["HOMEBREW_NO_EMOJI"] = "1"
            env["NONINTERACTIVE"] = "1"
            return try runSync(brew.brew, ["upgrade"] + (brew.head ? ["--fetch-HEAD"] : []) + [brew.formula], env: env, timeout: 900)
        }
        return try runSync(binary.path, ["update"], env: environment(), timeout: 600)
    }

    static func fitLabel(gigabytes: Double) -> String {
        let ram = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        // One threshold for badges and recommendations: weights within two-thirds of memory leave room for context.
        if gigabytes <= ram * 0.66 { return "Fits in memory" }
        if gigabytes < ram * 0.85 { return "Tight fit" }
        return "Exceeds memory"
    }

    struct Output { let code: Int32; let output: String }

    /// Stops every process below `pid`, deepest first.
    private static func terminateDescendants(of pid: pid_t, depth: Int = 0) {
        guard depth < 16, let out = try? runSync("/usr/bin/pgrep", ["-P", String(pid)], timeout: 5) else { return }
        for child in out.output.split(whereSeparator: \.isNewline).compactMap({ pid_t($0.trimmingCharacters(in: .whitespaces)) }) {
            terminateDescendants(of: child, depth: depth + 1)
            kill(child, SIGTERM)
        }
    }

    @discardableResult
    static func runSync(_ executable: String, _ arguments: [String], env: [String: String]? = nil,
                        directory: URL? = nil, timeout: TimeInterval) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let env { process.environment = env }
        if let directory { process.currentDirectoryURL = directory }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        // The deadline covers the process itself, not only its output: a child can close its pipes and keep running.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let deadline = DispatchTime.now() + timeout
        let reader = DispatchQueue.global()
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        reader.async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        if done.wait(timeout: deadline) == .timedOut || exited.wait(timeout: deadline) == .timedOut {
            // Its children too: a build's make and compilers would otherwise keep running.
            terminateDescendants(of: process.processIdentifier)
            process.terminate()
            throw Failure(errorDescription: "\(URL(fileURLWithPath: executable).lastPathComponent) \(arguments.first ?? "") timed out")
        }
        return Output(code: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    static func run(_ arguments: [String], timeout: TimeInterval) async throws -> Output {
        guard let binary else { throw Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        return try await Task.detached { try runSync(binary.path, arguments, env: environment(), timeout: timeout) }.value
    }
}

/// A long-running kapitsa command (pull, import) whose output is streamed and which can be cancelled.
@MainActor
final class StreamingCommand: ObservableObject {
    @Published var running = false
    @Published var lines: [String] = []
    @Published var exitCode: Int32?
    private var process: Process?

    func start(_ arguments: [String], finished: @escaping (Int32) -> Void = { _ in }) throws {
        guard let binary = Kapitsa.binary else { throw Kapitsa.Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.environment = Kapitsa.environment()
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            guard !text.isEmpty else { return }
            // Progress bars redraw with carriage returns; keep the newest state of each line.
            let parts = text.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n").map(String.init)
            Task { @MainActor in
                guard let self else { return }
                self.lines.append(contentsOf: parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                if self.lines.count > 400 { self.lines.removeFirst(self.lines.count - 400) }
            }
        }
        process.terminationHandler = { [weak self] process in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                self?.running = false
                self?.exitCode = process.terminationStatus
                finished(process.terminationStatus)
            }
        }
        lines = []
        exitCode = nil
        running = true
        try process.run()
        self.process = process
    }

    func cancel() {
        if let process, process.isRunning { process.interrupt() }
    }
}

/// Kapitsa, the engine Nearloop ships with (Engines.swift): it loads the models in the Library's folders.
struct KapitsaEngine: EngineDriver {
    var engine: Engine { .kapitsa }
    var name: String { "Kapitsa" }
    var features: EngineFeatures { [.benchmark, .offload, .manageFiles] }
    var tint: Color { .secondary }
    var owner: String { "nace" }
    var readiness: (path: String, status: String) { ("health", "ok") }
    var statsSource: String { "Live figures come from Kapitsa’s dashboard; the table lists finished requests." }

    func launch(_ model: LocalModel, _ settings: ServeSettings) throws -> ServeLaunch {
        guard let binary = Kapitsa.binary else { throw Kapitsa.Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        if let problem = Kapitsa.storageProblem() { throw Kapitsa.Failure(errorDescription: problem) }
        var arguments = ["serve", "--model", Kapitsa.loadPath(for: model.path), "--model-id", settings.apiId,
                         "--port", String(settings.port), "--context", settings.context,
                         "--disk-cache", settings.diskCache]
        if let slots = settings.concurrent { arguments += ["--slots", String(slots)] }
        // On this Mac only: Nearloop answers on the network itself (Gateway), and Kapitsa stays out of sight of the
        // Kapitsa servers on other Macs.
        arguments.append("--private")
        if !settings.apiKey.isEmpty { arguments += ["--api-key", settings.apiKey] }
        if let budget = settings.memoryBudgetGB { arguments += ["--mem-budget", String(format: "%.1f", budget)] }
        if !model.drafter.isEmpty { arguments += ["--dflash", Kapitsa.loadPath(for: model.drafter)] }
        let environment = Kapitsa.environment()
        // Kapitsa writes its own log under its data folder, and draws a live dashboard in a terminal.
        return ServeLaunch(executable: binary, arguments: arguments, environment: environment,
                           log: Kapitsa.home.appendingPathComponent("logs/serve-\(settings.port).log"),
                           writesOwnLog: true, dashboard: true, fast: environment["KAPITSA_PROFILE"] == "fast")
    }

    /// What the model's chat template switches: a template that reads reasoning_effort takes levels (Kapitsa passes
    /// low and medium to it, and leaves high to the template's own highest), one that reads only enable_thinking
    /// turns thinking on and off; a template with neither has nothing a request can change.
    func thinking(of model: LocalModel) -> ThinkingOptions? {
        let folder = URL(fileURLWithPath: model.path)
        let text = ["chat_template.jinja", "chat_template.json", "tokenizer_config.json"].compactMap { name -> String? in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)), data.count < 8_000_000 else { return nil }
            return String(decoding: data, as: UTF8.self)
        }.joined()
        if text.contains("reasoning_effort") { return ThinkingOptions(levels: ["low", "medium", "high"]) }
        if text.contains("enable_thinking") { return ThinkingOptions(levels: []) }
        return nil
    }

    func failure(in lines: [String]) -> String? {
        Kapitsa.reason(in: lines) ?? lines.last?.replacingOccurrences(of: "[kapitsa] ", with: "")
    }

    // Kapitsa's log lines; mirrors kapitsa_metrics.py.
    private static let request = LogStats.regex(#"\[kapitsa\] (?:chat|messages|responses): prompt (\d+) \(cached (\d+)\) in ([\d.]+|[-–]) ms.*?, (\d+) tokens in ([\d.]+) ms \(([\d.]+) tok/s\), ([^,]+)"#)
    private static let ready = LogStats.regex(#"engine ready: ([^,]+), context (\d+), [^,]+, ([^,]+)"#)
    private static let memory = LogStats.regex(#"memory: ([\d.]+ GB) allocated.*?budget ([\d.]+ GB)"#)
    private static let promptCache = LogStats.regex(#"SSD prefix cache: .*?, up to ([\d.]+ [KMGT]iB).*?: (\d+) conversations? taken back"#)
    private static let cycle = LogStats.regex(#"([\d.]+) tok/cycle"#)
    private static let fit = LogStats.regex(#"one conversation up to (\d+) of (\d+) tokens"#)
    private static let perToken = LogStats.regex(#"\((\d+) KB per token\)"#)

    func read(_ line: String, into stats: inout LogStats) -> FinishedRequest? {
        if let g = LogStats.groups(Self.ready, line) {
            stats.model = g[0]; stats.context = Int(g[1]); stats.decoding = g[2]; stats.readsImages = line.contains(", images on")
        }
        if line.contains("left out: this model can't read images") || line.contains("left out: this model can’t read images") {
            stats.imagesRefused += 1; stats.readsImages = false
        }
        if let g = LogStats.groups(Self.memory, line) { stats.allocated = g[0]; stats.budget = g[1] }
        if let g = LogStats.groups(Self.fit, line) { stats.usableContext = Int(g[0]) }
        if let g = LogStats.groups(Self.perToken, line) { stats.kvPerTokenKB = Int(g[0]) }
        if let g = LogStats.groups(Self.promptCache, line) { stats.promptCacheLimit = g[0]; stats.promptCacheRestored = Int(g[1]) ?? 0 }
        if line.contains("SSD prefix cache: no room") { stats.promptCacheNoRoom = true }
        if let range = line.range(of: "drafter: ") {
            stats.drafter = String(line[range.upperBound...].prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)
        }
        guard let g = LogStats.groups(Self.request, line) else { return nil }
        return FinishedRequest(prompt: Int(g[0]) ?? 0, cached: Int(g[1]) ?? 0, prefillMs: Double(g[2]), output: Int(g[3]) ?? 0,
                               decodeMs: Double(g[4]) ?? 0, tokensPerSecond: Double(g[5]) ?? 0,
                               finish: g[6].trimmingCharacters(in: .whitespaces),
                               draftYield: LogStats.groups(Self.cycle, line).flatMap { Double($0[0]) })
    }

    /// Kapitsa refused the model itself while loading (a `fatal:` line): the Library shows the folder as Unsupported.
    func rememberRefusal(of modelPath: String, from lines: [String]) -> Bool {
        ModelScanner.rememberRefusal(of: modelPath, from: lines)
        return true
    }

    /// The help's command list has a line `  claude, codex, opencode, … [--model M] …`; the lines
    /// `  kapitsa <agent>   <Name>` give the names.
    func readAgents() -> [(id: String, name: String)]? {
        guard let binary = Kapitsa.binary,
              let help = try? Kapitsa.runSync(binary.path, ["--help"], env: Kapitsa.environment(), timeout: 10).output,
              let parsed = Self.parseAgents(help), !parsed.isEmpty else { return nil }
        return parsed
    }

    static func parseAgents(_ help: String) -> [(id: String, name: String)]? {
        let lines = help.split(separator: "\n").map(String.init)
        guard let list = lines.first(where: { $0.range(of: "^\\s+[a-z0-9][a-z0-9-]*(, [a-z0-9][a-z0-9-]*)+ \\[--model", options: .regularExpression) != nil })
        else { return nil }
        let ids = list.trimmingCharacters(in: .whitespaces).components(separatedBy: " [")[0].components(separatedBy: ", ")
        return ids.map { id in
            let prefix = "kapitsa \(id) "
            let name = lines.lazy.map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) }
            return (id, (name?.isEmpty == false ? name : nil) ?? id)
        }
    }

    /// `kapitsa <agent> --port P`, which connects the agent to Kapitsa's server and starts it.
    func agentLaunch(_ agent: String, port: Int, apiKey: String, arguments: [String]) throws -> AgentLaunch {
        guard let binary = Kapitsa.binary else { throw Kapitsa.Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        var command = [binary.path, agent, "--port", String(port)]
        if !apiKey.isEmpty { command += ["--api-key", apiKey] }
        if !arguments.isEmpty { command += ["--"] + arguments }
        let env = Kapitsa.environment()
        let keys = ["KAPITSA_NO_AUTO_UPDATE", "KAPITSA_HOME", "HF_HOME", "HF_HUB_CACHE", "XDG_CACHE_HOME"]
        return AgentLaunch(command: command, environment: keys.compactMap { key in env[key].map { (key, $0) } })
    }
}
