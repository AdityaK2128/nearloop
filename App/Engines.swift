import Foundation
import SwiftUI

/// An engine Nearloop runs models with. What differs between engines is answered once per engine, by its
/// `EngineDriver` (KapitsaEngine in Kapitsa.swift, SplashEngine in Splash.swift); the server, the agents and the
/// screens ask the engine and never check which one it is. Adding an engine means a case here and a driver.
enum Engine: String, Codable, CaseIterable {
    case kapitsa, splash

    var driver: any EngineDriver {
        switch self {
        case .kapitsa: return KapitsaEngine()
        case .splash: return SplashEngine()
        }
    }

    var name: String { driver.name }
    func supports(_ feature: EngineFeatures) -> Bool { driver.features.contains(feature) }
    /// The bundled engine is the plain default; another one is marked in its colour wherever a model shows its engine.
    var tint: Color { driver.tint }

    /// The engine serving a server, from the owner its `/v1/models` names; nil for a server no engine here runs.
    static func serving(owner: String) -> Engine? { allCases.first { $0.driver.owner == owner } }
}

/// What Nearloop can do with an engine's models beyond loading them.
struct EngineFeatures: OptionSet {
    let rawValue: Int
    /// Benchmarks can measure its models (they run the engine's own bench).
    static let benchmark = EngineFeatures(rawValue: 1 << 0)
    /// iPhone Offload can run its models.
    static let offload = EngineFeatures(rawValue: 1 << 1)
    /// Nearloop moves and trashes its models' files; otherwise the engine manages them.
    static let manageFiles = EngineFeatures(rawValue: 1 << 2)
    /// Its models record whether their vision part is in, whatever their format.
    static let recordsVision = EngineFeatures(rawValue: 1 << 3)
}

/// The settings a model is served with, read once from Settings when it loads. Each engine turns them into its own
/// flags, so every engine gets the same settings.
struct ServeSettings {
    /// The port the engine listens on, on this Mac only: apps reach it through Nearloop's own (Gateway).
    let port: Int
    /// The name the API reports for the model.
    let apiId: String
    /// A model name every engine answers to with whatever model is loaded, so an app set up once keeps working when
    /// another model loads: Kapitsa takes any name, and Splash is given this one besides the model's own.
    static let anyModel = "local"
    /// The context preset chosen ("32k", "max"), and its tokens; nil tokens for "max", which leaves it to the engine.
    let context: String
    let contextTokens: Int?
    /// With Memory Protection on, the GPU memory the engine may use.
    let memoryBudgetGB: Double?
    /// Requests served at once; nil lets the engine choose.
    let concurrent: Int?
    /// The SSD prompt cache's size: "auto", "2G"…, "0" for off.
    let diskCache: String
    /// Whether Nearloop answers on the network; the engine itself never does.
    var shareOnNetwork: Bool
    var apiKey: String
    /// The loop adapter's folder the model loads with (Home › Loop); nil for none.
    let loopAdapter: String?
    /// Splash's Energy Mode, its share of GPU time (100: full speed).
    let gpuShare: Int
    /// A Splash model's LoRA adapter folder (Home › LoRA); nil for none.
    let lora: String?
    /// Splash loads 16-bit weights as 8-bit (`--weights auto`).
    let lighterWeights: Bool
    /// Splash keeps its SSD prompt cache across restarts (`--persistent-cache`), as Kapitsa's always is.
    let persistentCache: Bool
    /// How long Splash waits without a request before freeing the model's memory (`--idle-release`); nil: Splash's own.
    let idleRelease: String?
    /// The KV cache format the model keeps its context in (`--kv-format`); nil: Splash's own.
    let kvFormat: String?
    /// Splash's strict thinking (`--strict-thinking`): "auto" holds an agent's turn open while it thinks; nil: Splash's own.
    let strictThinking: String?

    init(model: LocalModel, context: String, port: Int, apiId: String, memoryBudgetGB: Double?) {
        self.port = port
        self.apiId = apiId
        self.context = context
        contextTokens = context == "max" ? nil : model.contextTokens(context)
        self.memoryBudgetGB = memoryBudgetGB
        concurrent = Prefs.slots
        diskCache = Prefs.diskCache
        shareOnNetwork = Prefs.shareOnNetwork
        apiKey = Prefs.apiKey
        loopAdapter = Prefs.loopAdapter(for: model)?.folder
        gpuShare = model.engine == .splash ? Prefs.splashEnergy.percent : 100
        lora = Prefs.lora(for: model)?.folder
        lighterWeights = model.engine == .splash && Prefs.splashLighterWeights
        persistentCache = model.engine == .splash && Prefs.splashKeepCache && Prefs.diskCache != "0"
        idleRelease = model.engine == .splash ? Prefs.splashIdleRelease : nil
        kvFormat = model.takesFourBitKV ? Splash.fourBitKV : nil
        strictThinking = model.engine == .splash && Prefs.splashStrictThinking ? "auto" : nil
    }

    /// What the model loads with besides itself, for the memory it measures: a loop's label, a LoRA, lighter weights,
    /// 4-bit context.
    var variant: String? {
        Self.variant(loop: loopAdapter.flatMap { LoopAdapter.read($0)?.label }, lora: lora.map { ($0 as NSString).lastPathComponent },
                     lighterWeights: lighterWeights, fourBitKV: kvFormat != nil)
    }

    /// A loop alone keeps its label as the key, as measurements made before LoRAs and lighter weights have it.
    static func variant(loop: String?, lora: String?, lighterWeights: Bool, fourBitKV: Bool = false) -> String? {
        let parts = [loop, lora.map { "LoRA " + $0 }, lighterWeights ? "8-bit weights" : nil, fourBitKV ? "4-bit context" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// How to run an engine's server for a model. Nearloop starts the process and reads the log; the engine says what.
struct ServeLaunch {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    /// The log the app reads finished requests from.
    let log: URL
    /// The engine writes the log itself; otherwise Nearloop sends the engine's output there.
    let writesOwnLog: Bool
    /// Run in a pseudo-terminal, where the engine draws a live dashboard the app reads (`DashboardReader`).
    let dashboard: Bool
    /// The engine's Fast or Precise profile, for the record; nil for an engine without one.
    var fast: Bool? = nil
    /// What the person should know about this load, said on Home: a setting it goes without, say.
    var note: String? = nil
}

/// What a running server says of itself once it is ready, for an engine that doesn't log it.
struct ServedStatus {
    /// The context a conversation can actually have, which memory can make smaller than the one asked for.
    var usableContext: Int?
    var allocated: String?
    /// The memory the engine allocated for the model, in bytes, when it says.
    var allocatedBytes: Int64?
    /// How many tokens of context the engine can keep in memory for this model, when it says: past them it keeps
    /// the rest on the SSD.
    var residentTokens: Int?
    /// The most memory the engine has held since it started, in bytes, when it says.
    var peakBytes: Int64?
}

/// How to start a coding agent against an engine's running server.
struct AgentLaunch {
    let command: [String]
    let environment: [(String, String)]
}

/// Everything Nearloop needs to know about one engine.
protocol EngineDriver {
    var engine: Engine { get }
    var name: String { get }
    var features: EngineFeatures { get }
    var tint: Color { get }
    /// The owner `/v1/models` names for its server's models: how a server it runs is recognised, Nearloop's or not.
    var owner: String { get }

    // Models
    /// Models it keeps itself, outside the Library's folders (none for an engine that loads those). Off the main thread.
    func installedModels() -> [LocalModel]
    /// The Library section those are listed under, and its title.
    var library: (path: String, title: String)? { get }
    /// A model's page on the web, when the engine knows where it came from.
    func modelPage(_ model: LocalModel) -> URL?
    /// How the model's thinking can be set, from its files; nil when it can't be. Reads files: `Thinking.options`
    /// keeps the answer.
    func thinking(of model: LocalModel) -> ThinkingOptions?

    // Serving
    func launch(_ model: LocalModel, _ settings: ServeSettings) throws -> ServeLaunch
    /// Finds out, off the main thread, what `launch` needs to know of the engine and would otherwise ask it there.
    func prepare() async
    /// The address that answers once the model is ready to serve, and the status it then reports.
    var readiness: (path: String, status: String) { get }
    /// What the ready server reports of itself; empty for an engine whose log says it. `logStart` is where this
    /// run's lines begin in the engine's log, which keeps earlier runs' lines above them.
    func servedStatus(port: Int, apiKey: String, logStart: UInt64?) async -> ServedStatus
    /// The line of a failed start's output that says why.
    func failure(in lines: [String]) -> String?
    /// For a start that failed before it was ready: remember that the engine refused the model, when its output
    /// says so. True when it did.
    func rememberRefusal(of modelPath: String, from lines: [String]) -> Bool
    /// Where the figures under the server's activity come from.
    var statsSource: String { get }
    /// Reads one line of its log: what it says of the engine's settings goes into `stats`, and a finished request
    /// is returned.
    func read(_ line: String, into stats: inout LogStats) -> FinishedRequest?

    // Agents
    /// The agents its launcher can start, by id with a name, read from the launcher itself; nil when it can't be
    /// read. Off the main thread.
    func readAgents() -> [(id: String, name: String)]?
    /// The command that starts an agent against its server on `port`, with the agent's own arguments after `--`.
    func agentLaunch(_ agent: String, port: Int, apiKey: String, arguments: [String]) throws -> AgentLaunch
}

extension EngineDriver {
    func prepare() async {}
    func installedModels() -> [LocalModel] { [] }
    var library: (path: String, title: String)? { nil }
    func modelPage(_ model: LocalModel) -> URL? { nil }
    func thinking(of model: LocalModel) -> ThinkingOptions? { nil }
    func servedStatus(port: Int, apiKey: String, logStart: UInt64?) async -> ServedStatus { ServedStatus() }
    func rememberRefusal(of modelPath: String, from lines: [String]) -> Bool { false }
    func failure(in lines: [String]) -> String? {
        let markers = ["fatal", "error", "permission denied", "can't", "can’t", "insufficient memory", "no such", "not enough"]
        return lines.last { line in markers.contains(where: line.lowercased().contains) } ?? lines.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

}

enum Engines {
    /// The engine serving on a port, by what its `/v1/models` says; nil when nothing answers or no engine here runs it.
    static func serving(port: Int, apiKey: String) async -> Engine? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 2)
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let owner = (object["data"] as? [[String: Any]])?.first?["owned_by"] as? String else { return nil }
        return Engine.serving(owner: owner)
    }

    /// Names joined for a sentence: "Kapitsa", "Kapitsa and Splash", "Kapitsa, Splash and X".
    static func list(_ names: [String], joiner: String = "and") -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " \(joiner) " + names.last!
    }
}
