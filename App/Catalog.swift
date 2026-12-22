import Foundation

struct CatalogVariant: Identifiable, Hashable {
    let id: String          // e.g. qwen3.6-35b-a3b:4bit, what `kapitsa pull` takes
    let family: String
    let variant: String
    let alias: String
    let gigabytes: Double
    var isDefault = false
    var forSmallerMacs = false

    var folder: URL { Kapitsa.downloads.appendingPathComponent("\(family)-\(variant)") }
    var downloaded: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.json").path) }
    var bytes: Int64 { Int64(gigabytes * 1e9) }
}

struct CatalogFamily: Identifiable, Hashable {
    let id: String
    var alias = ""
    var about = ""
    var format = ""
    var variants: [CatalogVariant] = []

    var title: String {
        id.split(separator: "-").map { part in
            let text = String(part)
            if text.first?.isNumber == true || text.count <= 3 { return text.uppercased() }
            return text.prefix(1).uppercased() + text.dropFirst()
        }.joined(separator: " ")
    }
    var defaultVariant: CatalogVariant? { variants.first(where: \.isDefault) ?? variants.first }
    var isMoE: Bool { about.localizedCaseInsensitiveContains("MoE") }
}

/// Kapitsa's model catalog, read from `kapitsa --help` (descriptions) and `kapitsa list` (every variant and size).
enum Catalog {

    static func load() throws -> [CatalogFamily] {
        guard let binary = Kapitsa.binary else { throw Kapitsa.Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        let help = try Kapitsa.runSync(binary.path, ["--help"], env: Kapitsa.environment(), timeout: 20).output
        let list = try Kapitsa.runSync(binary.path, ["list"], env: Kapitsa.environment(), timeout: 30).output
        return parse(help: help, list: list)
    }

    static func parse(help: String, list: String) -> [CatalogFamily] {
        var families: [CatalogFamily] = []
        var smaller: [String: String] = [:]
        var defaults: [String: String] = [:]
        let header = try! NSRegularExpression(pattern: #"^  ([a-z0-9][\w.\-]*)\s+\(([^)]+)\)\s+[\d.]+ GB\s+(.+)$"#)
        var current: Int?
        for line in help.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let match = header.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                func group(_ i: Int) -> String { String(line[Range(match.range(at: i), in: line)!]) }
                families.append(CatalogFamily(id: group(1), alias: group(2), about: group(3)))
                current = families.count - 1
            } else if let index = current, line.hasPrefix(String(repeating: " ", count: 20)) {
                let text = line.trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("also ") { continue }
                if families[index].format.isEmpty {
                    let id = families[index].id
                    defaults[id] = String(text.prefix { $0 != " " })
                    if let range = text.range(of: "smaller Macs: ") { smaller[id] = String(text[range.upperBound...].prefix { $0 != " " && $0 != ")" }) }
                    families[index].format = text.split(separator: ";").first.map(String.init) ?? text
                }
            } else if !line.hasPrefix(" ") {
                current = nil
            }
        }
        // `kapitsa list` prints downloaded models as rows ("  qwen3.8-27b:4bit    20.17 GB  weights + …") and
        // the rest on one line that starts "Available:" (or "Also available:" once something is downloaded).
        let entry = try! NSRegularExpression(pattern: #"([\w.\-]+):([\w.\-]+) \(([^,]+), ([\d.]+) GB\)"#)
        let downloaded = try! NSRegularExpression(pattern: #"^\s+([\w.\-]+):([\w.\-]+)\s+([\d.]+) GB\b"#, options: .anchorsMatchLines)
        var found: [(family: String, variant: String, alias: String, gigabytes: Double)] = []
        for match in downloaded.matches(in: list, range: NSRange(list.startIndex..., in: list)) {
            func group(_ i: Int) -> String { String(list[Range(match.range(at: i), in: list)!]) }
            found.append((group(1), group(2), "", Double(group(3)) ?? 0))
        }
        let listLine = list.split(separator: "\n").first { $0.hasPrefix("Available:") || $0.hasPrefix("Also available:") }.map(String.init) ?? ""
        for match in entry.matches(in: listLine, range: NSRange(listLine.startIndex..., in: listLine)) {
            func group(_ i: Int) -> String { String(listLine[Range(match.range(at: i), in: listLine)!]) }
            found.append((group(1), group(2), group(3), Double(group(4)) ?? 0))
        }
        for row in found {
            let family = row.family, variant = row.variant
            let alias = row.alias.isEmpty ? (families.first { $0.id == family }?.alias ?? "") : row.alias
            var item = CatalogVariant(id: "\(family):\(variant)", family: family, variant: variant, alias: alias,
                                      gigabytes: row.gigabytes)
            item.isDefault = defaults[family] == variant
            item.forSmallerMacs = smaller[family] == variant
            if let index = families.firstIndex(where: { $0.id == family }) {
                families[index].variants.append(item)
            } else {
                families.append(CatalogFamily(id: family, variants: [item]))
            }
        }
        return families.filter { !$0.variants.isEmpty }
    }

    /// What Kapitsa's catalog says about one variant beyond `kapitsa list`: the Hugging Face repository it
    /// downloads from, and the files it fetches alongside to speed it up.
    struct Details: Equatable {
        let repo: String?
        let speedups: [String]
        /// Hugging Face repositories of this family's DFlash drafters (offered to matching downloaded models).
        var drafters: [String] = []

        var modelCard: URL? { repo.flatMap { URL(string: "https://huggingface.co/\($0)") } }
    }

    /// From `kapitsa pull <spec> --dry-run --json`, which downloads nothing. A family's description says when
    /// it drafts from prompt lookup instead of companion files.
    static func details(_ variant: CatalogVariant, about: String) -> Details? {
        guard let output = try? Kapitsa.runSync(Kapitsa.binary?.path ?? "", ["pull", variant.id, "--dry-run", "--json"],
                                                env: Kapitsa.environment(), timeout: 60).output,
              let line = output.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
        // Kapitsa names companions by kind ("mtp", "mtp-sidecar", "dflash2", "dflash", …); any other kind is
        // still a drafter of some sort.
        var speedups: [String] = [], drafters: [String] = []
        for companion in (json["companions"] as? [[String: Any]]) ?? [] {
            guard let kind = (companion["kind"] as? String)?.lowercased() else { continue }
            let name = kind.hasPrefix("mtp") ? "MTP" : kind.contains("dflash") ? "DFlash" : "Drafter"
            if !speedups.contains(name) { speedups.append(name) }
            if kind.contains("dflash"), let repo = companion["repo"] as? String, !drafters.contains(repo) { drafters.append(repo) }
        }
        if about.localizedCaseInsensitiveContains("prompt lookup") { speedups.append("Prompt lookup") }
        return Details(repo: json["repo"] as? String, speedups: speedups, drafters: drafters)
    }

    /// Kapitsa drafts this family's tokens with a trained network: its MTP heads, a DFlash drafter or another drafter.
    static func drafted(_ details: Details?) -> Bool {
        details?.speedups.contains { $0 != "Prompt lookup" } ?? false
    }

    static func fits(_ variant: CatalogVariant) -> Bool { Kapitsa.fitLabel(gigabytes: variant.gigabytes).hasPrefix("Fits") }

    /// Whether Kapitsa's own description of a family presents it for coding or agents.
    static func codingOriented(_ family: CatalogFamily) -> Bool {
        family.about.range(of: #"\b(code|coder|coding|agent|agents|agentic|tool calls?)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The model to suggest first on this Mac, decided from Kapitsa's catalog rather than a fixed list: the
    /// largest variant that fits this Mac's memory (each family's default, or its variant for smaller Macs),
    /// preferring families Kapitsa describes for coding or agents, and of those the ones Kapitsa runs with a trained
    /// drafter (MTP heads or a DFlash drafter, from `details`), which write fastest; prompt lookup alone doesn't count.
    /// Nil while the details are still being read and none of those is known yet, so the pick doesn't change under
    /// the reader.
    static func recommended(_ families: [CatalogFamily], details: [String: Details], loading: Bool) -> CatalogVariant? {
        let candidates = families.flatMap { family in
            ([family.defaultVariant].compactMap { $0 } + family.variants.filter(\.forSmallerMacs))
                .filter(fits).map { (variant: $0, coding: codingOriented(family), drafted: drafted(details[family.id])) }
        }
        let preferred = candidates.contains(where: \.coding) ? candidates.filter(\.coding) : candidates
        let drafted = preferred.filter(\.drafted)
        if drafted.isEmpty && loading { return nil }
        let pool = drafted.isEmpty ? preferred : drafted
        return pool.max { $0.variant.gigabytes < $1.variant.gigabytes }?.variant
    }
}

/// Searches Hugging Face for MLX models Kapitsa can run.
enum HuggingFace {
    struct Model: Identifiable, Decodable, Hashable {
        let id: String
        let downloads: Int?
        let likes: Int?
        let tags: [String]?
        let lastModified: String?
        /// When the repository was first pushed: how new a trending upload is.
        var createdAt: String? = nil
        let trendingScore: Double?
        let config: Config?
        let safetensors: Safetensors?
        let baseModels: BaseModels?

        /// What the listing carries of config.json: the type, the quantization and the chat template. Not the
        /// whole file, so vision and context settings are read on Verify. Every field is optional and tolerant:
        /// an odd value in one repository must not lose the whole page.
        struct Config: Decodable, Hashable {
            var modelType: String?
            var quantization: Quantization?
            var chatTemplate: String?
            enum CodingKeys: String, CodingKey { case modelType = "model_type", quantizationConfig = "quantization_config", quantization, chatTemplateJinja = "chat_template_jinja" }
            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                modelType = try? values.decodeIfPresent(String.self, forKey: .modelType)
                quantization = (try? values.decodeIfPresent(Quantization.self, forKey: .quantizationConfig))
                    ?? (try? values.decodeIfPresent(Quantization.self, forKey: .quantization))
                chatTemplate = try? values.decodeIfPresent(String.self, forKey: .chatTemplateJinja)
            }
        }
        struct Quantization: Decodable, Hashable {
            let bits: Int?
            let groupSize: Int?
            enum CodingKeys: String, CodingKey { case bits, groupSize = "group_size" }
        }
        /// Parameter counts by stored type, as the Hub reads them from the safetensors headers. Packed quantized
        /// weights (U32 in MLX) are counted as parameters, not as the 32-bit words that hold them.
        struct Safetensors: Decodable, Hashable {
            let parameters: [String: Int64]?
            let total: Int64?
        }
        struct BaseModels: Decodable, Hashable {
            let relation: String?
            let models: [Base]?
            struct Base: Decodable, Hashable { let id: String }
        }

        var modelType: String? { config?.modelType ?? tags?.first { ModelScanner.isQwen($0) || ModelScanner.otherTypes.contains($0) } }
        /// Bits per weight of the quantized layers, from the config; else from a "4-bit"-style tag.
        var bits: Int? {
            config?.quantization?.bits ?? tags?.lazy.compactMap { $0.hasSuffix("-bit") ? Int($0.dropLast(4)) : nil }.first
        }
        var groupSize: Int? { config?.quantization?.groupSize }
        /// An oQh build, by the tag oMLX gives it (the listing's config leaves out `omlx_oqh`; Verify reads it).
        var isOQh: Bool { tags?.contains { $0.lowercased() == "oqh" } ?? false }
        /// The weights' size from the Hub's parameter counts: quantized weights take `bits` per parameter plus their
        /// groups' scales and biases, the rest
        /// their own width. Within a few percent of the files; `size(_:)` reads the exact figure. Nil when the
        /// counts or the bits are unknown, rather than a guess.
        var estimatedBytes: Int64? {
            guard let parameters = safetensors?.parameters, !parameters.isEmpty else { return nil }
            var bytes = 0.0
            for (type, count) in parameters {
                switch type {
                case "U32", "I32":
                    guard let bits else { return nil }
                    // Each group of `group_size` weights also stores a 16-bit scale and bias: 32 / group_size bits
                    // more per weight (half a bit at group 64), about a tenth of a 4-bit model. The listing's config
                    // carries only the bits, so MLX's default group of 64 stands in for the size it leaves out.
                    let group = groupSize ?? 64
                    let overhead = group > 0 ? 32 / Double(group) : 0
                    bytes += Double(count) * (Double(bits) + overhead) / 8
                case "BF16", "F16", "I16", "U16": bytes += Double(count) * 2
                case "F64", "I64", "U64": bytes += Double(count) * 8
                case "U8", "I8", "BOOL", "F8_E4M3", "F8_E5M2": bytes += Double(count)
                default: bytes += Double(count) * 4
                }
            }
            return Int64(bytes)
        }
        /// The chat template renders tool definitions and tool calls.
        var handlesTools: Bool { config?.chatTemplate?.contains("tool_call") ?? false }
        /// The chat template has a thinking switch (Qwen's enable_thinking) or a thinking block.
        var handlesThinking: Bool { config?.chatTemplate.map { $0.contains("enable_thinking") || $0.contains("<think>") } ?? false }
        var baseModel: String? { baseModels?.models?.first?.id }
        /// The model this upload is a build of: the model it was quantized from, as its card names it; else itself
        /// (an original, or a fine-tune, which is a model of its own).
        var model: String {
            guard baseModels?.relation?.lowercased() == "quantized", let base = baseModel else { return id }
            return base
        }
        var updated: Date? { lastModified.flatMap { Model.dates.date(from: $0) ?? Model.plainDates.date(from: $0) } }
        var created: Date? { createdAt.flatMap { Model.dates.date(from: $0) ?? Model.plainDates.date(from: $0) } }
        private static let dates: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
        private static let plainDates = ISO8601DateFormatter()
    }

    /// The Hub's own orderings, plus size, which is sorted here from the listing's parameter counts.
    enum Sort: String, CaseIterable, Identifiable {
        case downloads, trending = "trendingScore", likes, updated = "lastModified", size
        var id: String { rawValue }
        var title: String {
            switch self {
            case .downloads: return "Downloads"
            case .trending: return "Trending"
            case .likes: return "Likes"
            case .updated: return "Recently Updated"
            case .size: return "Size"
            }
        }
        var hubField: String { self == .size ? Sort.downloads.rawValue : rawValue }
    }

    struct Details {
        let bytes: Int64
        let problem: String?
        /// The config has a vision tower (vision_config), so the upload answers about images too.
        var vision = false
        /// The repository ships MTP heads (multi-token prediction), which Kapitsa uses as they are.
        var hasMTP = false
        /// A DFlash drafter from Kapitsa's catalog whose shape matches this model, and its size.
        var drafter: String?
        var drafterBytes: Int64 = 0
        /// The repository is one Kapitsa's catalog downloads from: `kapitsa pull` takes the catalog's own build of
        /// it (its pinned revision and files), whatever family it is.
        var catalogBuild = false
    }

    /// One request lists the models with their config, parameter counts, dates and base models (the `expand`
    /// fields), so each row can show its size, bits and template features without a request of its own.
    static func search(_ query: String, sort: Sort = .downloads, limit: Int = 50) async throws -> [Model] {
        var components = URLComponents(string: "https://huggingface.co/api/models")!
        components.queryItems = [URLQueryItem(name: "search", value: query), URLQueryItem(name: "filter", value: "mlx"),
                                 URLQueryItem(name: "sort", value: sort.hubField), URLQueryItem(name: "direction", value: "-1"),
                                 URLQueryItem(name: "limit", value: String(limit))]
            + ["config", "safetensors", "lastModified", "createdAt", "downloads", "likes", "tags", "trendingScore", "baseModels"]
                .map { URLQueryItem(name: "expand[]", value: $0) }
        let (data, response) = try await URLSession.shared.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Kapitsa.Failure(errorDescription: "Unable to reach Hugging Face. Check your internet connection.") }
        return try JSONDecoder().decode([Model].self, from: data)
    }

    /// New models among `found` (most trending first): uploads of a Qwen Kapitsa runs first pushed after `since`,
    /// each model once, by its most trending build that `fits`, so one model's many sizes, or one uploader's, can't
    /// fill the list, and a model shows only when this Mac can hold a build of it. Uncensored builds are left to
    /// their own list, and oQh builds out, since Kapitsa can't read them.
    static func newModels(_ found: [Model], since: Date, limit: Int, runs: (String) -> Bool = Kapitsa.runs,
                          fits: (Model) async -> Bool) async -> [Model] {
        var seen = Set<String>(), picked: [Model] = []
        for model in found where picked.count < limit {
            guard let type = model.config?.modelType, ModelScanner.isQwen(type), runs(type), let created = model.created, created > since,
                  !Uncensored.terms.contains(where: { model.id.lowercased().contains($0) }), !model.isOQh,
                  !seen.contains(model.model.lowercased()), await fits(model) else { continue }
            seen.insert(model.model.lowercased())
            picked.append(model)
        }
        return picked
    }

    /// One repository by name, with the same fields as a search row: for a pasted org/name or address, which the
    /// search would miss when the repository is not tagged mlx (an official upload in another format, say).
    /// Nil when there is no such repository.
    static func model(_ id: String) async throws -> Model? {
        var components = URLComponents(string: "https://huggingface.co/api/models/\(id)")!
        components.queryItems = ["config", "safetensors", "lastModified", "createdAt", "downloads", "likes", "tags", "trendingScore", "baseModels"]
            .map { URLQueryItem(name: "expand[]", value: $0) }
        let (data, response) = try await URLSession.shared.data(from: components.url!)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(Model.self, from: data)
        case 401, 403, 404: return nil
        default: throw Kapitsa.Failure(errorDescription: "Unable to reach Hugging Face. Check your internet connection.")
        }
    }

    /// What the repository's current revision holds, from one listing of its files.
    struct Files {
        /// The files added up: what a download writes. (The Hub's `usedStorage` counts every revision ever
        /// pushed, often twice that.)
        let bytes: Int64
        /// An MLX upload that kept the model's vision tower ships its image preprocessor settings with it; a
        /// text-only conversion drops both. Verify reads the config itself, which is the final word.
        let vision: Bool
    }

    /// Read once per repository, when its row appears or the size sort asks for it; kept in AppStore.hubFiles.
    static func files(_ id: String) async -> Files? {
        if let known = await MainActor.run(body: { AppStore.shared.hubFiles[id] }) { return known }
        guard let info = try? await json("https://huggingface.co/api/models/\(id)?blobs=true") else { return nil }
        let siblings = (info["siblings"] as? [[String: Any]]) ?? []
        let bytes = siblings.reduce(Int64(0)) { $0 + Int64(($1["size"] as? Int) ?? 0) }
        guard bytes > 0 else { return nil }
        let names = siblings.compactMap { $0["rfilename"] as? String }
        let result = Files(bytes: bytes, vision: names.contains("preprocessor_config.json"))
        await MainActor.run { AppStore.shared.hubFiles[id] = result }
        return result
    }

    /// Download size and whether the repository's config is one Kapitsa runs. `catalog` maps the repositories
    /// Kapitsa's catalog downloads from to the size of the build it takes there; `types` are the model types that
    /// catalog covers.
    static func details(_ id: String, drafters: [String] = [], catalog: [String: Int64] = [:], types: Set<String> = []) async throws -> Details {
        let info = URL(string: "https://huggingface.co/api/models/\(id)?blobs=true")!
        let (data, _) = try await URLSession.shared.data(from: info)
        let object = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let siblings = (object["siblings"] as? [[String: Any]]) ?? []
        let bytes = siblings.reduce(Int64(0)) { $0 + Int64(($1["size"] as? Int) ?? 0) }
        let configURL = URL(string: "https://huggingface.co/\(id)/resolve/main/config.json")!
        let (configData, response) = try await URLSession.shared.data(from: configURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let config = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
            return Details(bytes: bytes, problem: "No config.json found. The repository may be gated (set HF_TOKEN) or not an MLX model.")
        }
        let type = config["model_type"] as? String ?? "unknown"
        guard ModelScanner.family(config) == "qwen" else {
            // Another family: Kapitsa downloads it only as its catalog's build, and runs it only with an engine that knows it.
            if let size = catalog[id] ?? catalog.first(where: { $0.key.lowercased() == id.lowercased() })?.value {
                var result = Details(bytes: size > 0 ? size : bytes, problem: nil)
                result.vision = config["vision_config"] != nil
                result.catalogBuild = true
                result.hasMTP = await shipsMTP(id, siblings: siblings)
                return result
            }
            if types.contains(ModelScanner.familyType(type)) {
                return Details(bytes: bytes, problem: "Kapitsa runs \(type) models. Nearloop downloads this family as the catalog's own build, from the repository the catalog names: look under Kapitsa Catalog.")
            }
            return Details(bytes: bytes, problem: "Unsupported architecture: \(type). The engine in use has no \(type) model in its catalog; Hugging Face downloads of other families take MLX models of Qwen 3.5 or later.")
        }
        var result = Details(bytes: bytes, problem: ModelScanner.quantizationError(config))
        result.vision = config["vision_config"] != nil
        result.hasMTP = await shipsMTP(id, siblings: siblings)
        // A drafter fits when it was built for a model of exactly this shape (layers, width, vocabulary).
        if let signature = ModelScanner.targetSignature(config) {
            for repo in drafters {
                guard let draft = try? await json("https://huggingface.co/\(repo)/resolve/main/config.json"),
                      ModelScanner.drafterSignature(draft) == signature else { continue }
                result.drafter = repo
                let info = try? await json("https://huggingface.co/api/models/\(repo)?blobs=true")
                result.drafterBytes = ((info?["siblings"] as? [[String: Any]]) ?? []).reduce(0) { $0 + Int64(($1["size"] as? Int) ?? 0) }
                break
            }
        }
        return result
    }

    /// Whether the repository ships multi-token-prediction heads: in a file of their own (mtp*.safetensors) or as
    /// mtp.* tensors in the weights, read from the index.
    private static func shipsMTP(_ id: String, siblings: [[String: Any]]) async -> Bool {
        let names = siblings.compactMap { $0["rfilename"] as? String }
        if names.contains(where: { URL(fileURLWithPath: $0).lastPathComponent.lowercased().hasPrefix("mtp") }) { return true }
        guard names.contains("model.safetensors.index.json"),
              let index = try? await json("https://huggingface.co/\(id)/resolve/main/model.safetensors.index.json"),
              let map = index["weight_map"] as? [String: Any] else { return false }
        return map.keys.contains { $0.hasPrefix("mtp.") || $0.contains(".mtp.") }
    }

    private static func json(_ address: String) async throws -> [String: Any]? {
        guard let url = URL(string: address) else { return nil }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// "org/name" from a repository id or a huggingface.co address.
    static func repositoryID(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = value.range(of: "huggingface.co/") { value = String(value[range.upperBound...]) }
        let parts = value.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard parts.count >= 2, parts[0] != "models", parts[0] != "datasets", parts[0] != "spaces" else { return nil }
        let id = "\(parts[0])/\(parts[1])"
        return id.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil ? id : nil
    }
}

/// A download's speed over its last minute, and from it the time left.
struct Throughput {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    static let window: TimeInterval = 60

    mutating func record(_ bytes: Int64, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // Fewer bytes than before (files replaced, a restart): what came before says nothing about now.
        if let last = samples.last, bytes < last.bytes { samples.removeAll() }
        if let last = samples.last, time - last.time < 1 { samples[samples.count - 1] = (time, bytes) } else { samples.append((time, bytes)) }
        samples.removeAll { time - $0.time > Self.window }
    }

    /// Bytes a second, once it has run for a few seconds and fetched something.
    var bytesPerSecond: Double? {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= 5, last.bytes > first.bytes else { return nil }
        return Double(last.bytes - first.bytes) / (last.time - first.time)
    }

    func secondsLeft(of total: Int64) -> Double? {
        guard let rate = bytesPerSecond, total > 0, let last = samples.last else { return nil }
        return Double(max(0, total - last.bytes)) / rate
    }

    func left(of total: Int64) -> String? { secondsLeft(of: total).map(Self.describe) }

    static func describe(_ seconds: Double) -> String {
        if seconds < 60 { return "under a minute left" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "about \(minutes) min left" }
        let rest = minutes % 60
        return rest == 0 ? "about \(minutes / 60) h left" : "about \(minutes / 60) h \(rest) min left"
    }
}

/// Downloads run `kapitsa pull`; progress is measured from the size of the folder it fills.
@MainActor
final class Downloads: ObservableObject {
    enum State: Equatable { case preparing, running, pausing, paused, failed(String), finished }

    struct Job: Identifiable {
        let id: String
        var title: String
        var expected: Int64
        var folder: URL?
        var done: Int64 = 0 { didSet { speed.record(done) } }
        /// Speed is measured only while it runs: a pause or a restart starts it over.
        var state = State.preparing { didSet { if state != .running { speed = Throughput() } } }
        var lastLine = ""
        var speed = Throughput()
        /// "about 12 min left", while it runs and once its speed is known.
        var timeLeft: String? { state == .running ? speed.left(of: expected) : nil }
        var fraction: Double { expected > 0 ? min(0.99, Double(done) / Double(expected)) : 0 }
        /// Busy: a second start or a pause is meaningless until this state changes.
        var busy: Bool { [.preparing, .running, .pausing].contains(state) }
        var showsProgress: Bool { state != .finished }
    }

    static let shared = Downloads()
    @Published private(set) var jobs: [String: Job] = [:]
    #if NEARLOOP_TESTS
    func put(_ job: Job) { jobs[job.id] = job }
    #endif
    var finished: (String) -> Void = { _ in }
    private var processes: [String: Process] = [:]

    var active: [Job] { jobs.values.filter(\.busy).sorted { $0.title < $1.title } }

    /// Starts or resumes a download. Ignored while one for the same model is preparing, running or pausing.
    func start(_ spec: String, title: String, expectedBytes: Int64) {
        if drafters.values.contains(spec) { startFiles(spec, title: title, expectedBytes: expectedBytes); return }
        // A model's drafter comes along whenever the model starts or resumes.
        if let drafter = attachedDrafter(of: spec), jobs[drafter]?.state != .finished, jobs[drafter]?.busy != true {
            startFiles(drafter, title: "\(spec) drafter", expectedBytes: jobs[drafter]?.expected ?? 0)
        }
        guard processes[spec] == nil, jobs[spec]?.busy != true else { return }
        if var job = jobs[spec] {
            // Resuming: keep the progress already on disk instead of dropping back to zero.
            job.state = .preparing
            job.expected = expectedBytes > 0 ? expectedBytes : job.expected
            jobs[spec] = job
        } else {
            jobs[spec] = Job(id: spec, title: title, expected: expectedBytes)
        }
        Task {
            // Resumed without a size (after a relaunch, before Verify): ask Hugging Face for the total.
            if jobs[spec]?.expected ?? 0 <= 0, let total = await Self.repositorySize(spec) { jobs[spec]?.expected = total }
            do {
                let plan = try await Kapitsa.run(["pull", spec, "--dry-run", "--json"], timeout: 60)
                let json = plan.output.split(separator: "\n").last { $0.hasPrefix("{") }.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                guard plan.code == 0, let json else {
                    jobs[spec]?.state = .failed(plan.output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n").last ?? "Model not found.")
                    return
                }
                if let dir = json["dir"] as? String { jobs[spec]?.folder = URL(fileURLWithPath: dir) }
                if json["downloaded"] as? Bool == true { complete(spec); return }
                // Paused while preparing: don't start the transfer.
                guard jobs[spec]?.state == .preparing else { jobs[spec]?.state = .paused; return }
                try run(spec)
            } catch {
                jobs[spec]?.state = .failed(error.localizedDescription)
            }
        }
    }

    private func run(_ spec: String) throws {
        guard let binary = Kapitsa.binary else { throw Kapitsa.Failure(errorDescription: "Kapitsa engine not found. Reinstall Nearloop.") }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["pull", spec]
        process.environment = Kapitsa.environment()
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            let lines = text.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n")
                .map { Kapitsa.clean(String($0)) }
                .filter { !$0.isEmpty }
            guard let last = lines.last else { return }
            Task { @MainActor in self?.jobs[spec]?.lastLine = last }
        }
        process.terminationHandler = { [weak self] finished in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self else { return }
                self.processes[spec] = nil
                if finished.terminationStatus == 0 { self.complete(spec) }
                else if self.jobs[spec]?.state == .pausing || finished.terminationReason == .uncaughtSignal || finished.terminationStatus == 130 { self.jobs[spec]?.state = .paused }
                else { self.jobs[spec]?.state = .failed(self.jobs[spec]?.lastLine ?? "Download failed (code \(finished.terminationStatus)).") }
            }
        }
        try process.run()
        processes[spec] = process
        jobs[spec]?.state = .running
        Task { [weak self] in
            while let self, self.processes[spec] != nil {
                if let folder = self.jobs[spec]?.folder {
                    let size = await Task.detached { SystemMemory.allocatedBytes(folder) }.value
                    self.jobs[spec]?.done = size
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func complete(_ spec: String) {
        jobs[spec]?.state = .finished
        jobs[spec]?.done = jobs[spec]?.expected ?? 0
        placeDrafters()
        finished(spec)
    }

    /// Model download → the drafter that comes with it; models of the same shape can want the same one. Kept across
    /// launches, so a paused pair resumes together.
    private var drafters: [String: String] = Downloads.savedDrafters() {
        didSet { UserDefaults.standard.set(drafters, forKey: "downloadDrafters") }
    }

    /// Up to 3.13 they were kept the other way round, by drafter, under another key.
    private static func savedDrafters() -> [String: String] {
        if let saved = UserDefaults.standard.dictionary(forKey: "downloadDrafters") as? [String: String] { return saved }
        let byDrafter = UserDefaults.standard.dictionary(forKey: "downloadAttachments") as? [String: String] ?? [:]
        return Dictionary(byDrafter.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
    }

    /// Where each drafter downloaded since launch went: into the first model that wanted it. The next one gets a copy.
    private var placed: [String: URL] = [:]
    /// The models a drafter is being copied into now.
    private var receiving: Set<String> = []

    /// Once both are downloaded, the drafter moves into the model's folder as dflash2/, which makes it that
    /// model's own drafter (see ModelScanner.pairDrafters).
    func attach(drafter: String, to model: String) { drafters[model] = drafter }

    func attachedDrafter(of model: String) -> String? { drafters[model] }

    /// The model downloads a drafter download belongs to.
    func attachedModels(of drafter: String) -> [String] { drafters.filter { $0.value == drafter }.map(\.key) }

    /// A finished drafter's files: still where they were downloaded, or in the model they were moved into.
    private func files(of drafter: String) -> URL? {
        [jobs[drafter]?.folder, placed[drafter]].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Downloads a repository's config and weights straight from Hugging Face with curl (resumable), checking
    /// each file's SHA-256. For drafters, which `kapitsa pull` doesn't take (it pulls Qwen3.5-family models).
    func startFiles(_ repo: String, title: String, expectedBytes: Int64) {
        // Downloaded since launch and gone again, with the model it went into: from the start.
        if jobs[repo]?.state == .finished, files(of: repo) == nil { jobs[repo] = nil }
        guard processes[repo] == nil, jobs[repo]?.busy != true, jobs[repo]?.state != .finished else { return }
        if var job = jobs[repo] {
            job.state = .preparing
            jobs[repo] = job
        } else {
            jobs[repo] = Job(id: repo, title: title, expected: expectedBytes)
        }
        let folder = Kapitsa.downloads.appendingPathComponent(repo.replacingOccurrences(of: "/", with: "--"))
        jobs[repo]?.folder = folder
        Task { await fetchFiles(repo, into: folder) }
    }

    private func fetchFiles(_ repo: String, into folder: URL) async {
        do {
            let (data, response) = try await URLSession.shared.data(from: URL(string: "https://huggingface.co/api/models/\(repo)?blobs=true")!)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Kapitsa.Failure(errorDescription: "\(repo) is not available on Hugging Face.")
            }
            // Top-level config and weights only: no README, images or other folders.
            let files: [(name: String, size: Int64, sha: String?)] = ((object["siblings"] as? [[String: Any]]) ?? []).compactMap {
                guard let name = $0["rfilename"] as? String, !name.contains("/"),
                      name.hasSuffix(".json") || name.hasSuffix(".safetensors") else { return nil }
                return (name, Int64(($0["size"] as? Int) ?? 0), ($0["lfs"] as? [String: Any])?["sha256"] as? String)
            }
            guard files.contains(where: { $0.name.hasSuffix(".safetensors") }) else {
                throw Kapitsa.Failure(errorDescription: "\(repo) has no weights to download.")
            }
            jobs[repo]?.expected = files.reduce(0) { $0 + $1.size }
            guard jobs[repo] != nil else { return }  // cancelled while the API call ran: leave no empty folder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard jobs[repo]?.state == .preparing else { jobs[repo]?.state = .paused; return }
            jobs[repo]?.state = .running
            track(repo)
            for file in files {
                let target = folder.appendingPathComponent(file.name)
                let size = ((try? FileManager.default.attributesOfItem(atPath: target.path)[.size]) as? NSNumber)?.int64Value
                if size == file.size { continue }  // finished and checked in an earlier run
                let partial = folder.appendingPathComponent(file.name + ".part")
                let address = "https://huggingface.co/\(repo)/resolve/main/\(file.name)"
                jobs[repo]?.lastLine = "Downloading \(file.name)…"
                let code = await runToEnd(repo, "/usr/bin/curl", ["-fsSL", "--retry", "3", "-C", "-", "-o", partial.path, address])
                if jobs[repo]?.state == .pausing { jobs[repo]?.state = .paused; return }
                guard code == 0 else { throw Kapitsa.Failure(errorDescription: "Downloading \(file.name) failed (curl \(code)). Retry to resume it.") }
                if let sha = file.sha {
                    jobs[repo]?.lastLine = "Checking \(file.name)…"
                    let path = partial.path
                    let sum = await Task.detached { (try? Kapitsa.runSync("/usr/bin/shasum", ["-a", "256", path], timeout: 1800))?.output }.value
                    guard sum?.split(separator: " ").first.map(String.init) == sha else {
                        try? FileManager.default.removeItem(at: partial)
                        throw Kapitsa.Failure(errorDescription: "\(file.name) didn’t match its checksum and was removed. Retry to download it again.")
                    }
                }
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: partial, to: target)
            }
            complete(repo)
        } catch {
            jobs[repo]?.state = .failed(error.localizedDescription)
        }
    }

    /// Total bytes of a Hugging Face repository ("org/name"); nil for catalog names or when offline.
    static func repositorySize(_ spec: String) async -> Int64? {
        guard HuggingFace.repositoryID(spec) == spec,
              let url = URL(string: "https://huggingface.co/api/models/\(spec)?blobs=true"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let total = ((object["siblings"] as? [[String: Any]]) ?? []).reduce(Int64(0)) { $0 + Int64(($1["size"] as? Int) ?? 0) }
        return total > 0 ? total : nil
    }

    /// Runs a process as this download's current one (so Pause stops it) and waits for it to end.
    private func runToEnd(_ spec: String, _ executable: String, _ arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                Task { @MainActor in
                    self.processes[spec] = nil
                    continuation.resume(returning: finished.terminationStatus)
                }
            }
            do {
                try process.run()
                processes[spec] = process
            } catch {
                continuation.resume(returning: -1)
            }
        }
    }

    /// Progress from the size of the folder being filled, while the download runs.
    private func track(_ spec: String) {
        Task { [weak self] in
            while let self, [.running, .pausing].contains(self.jobs[spec]?.state) {
                if let folder = self.jobs[spec]?.folder {
                    let size = await Task.detached { SystemMemory.allocatedBytes(folder) }.value
                    self.jobs[spec]?.done = size
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func placeDrafters() {
        for (model, drafter) in drafters where !receiving.contains(model) {
            guard let job = jobs[drafter], job.state == .finished, jobs[model]?.state == .finished else { continue }
            let modelFolder = jobs[model]?.folder ?? Kapitsa.downloads.appendingPathComponent(model.replacingOccurrences(of: "/", with: "--"))
            let target = modelFolder.appendingPathComponent("dflash2")
            if FileManager.default.fileExists(atPath: target.path) { drafters[model] = nil; continue }
            guard let source = files(of: drafter) else {
                startFiles(drafter, title: job.title, expectedBytes: job.expected)
                continue
            }
            if source == placed[drafter] { copy(drafter, from: source, to: target, for: model); continue }
            drafters[model] = nil
            do {
                try FileManager.default.moveItem(at: source, to: target)
                placed[drafter] = target
            } catch {
                jobs[drafter]?.lastLine = "Drafter kept at \(source.path): \(error.localizedDescription)"
            }
        }
    }

    /// Gives `model` its own copy of a drafter another model has, under another name until it's whole. (On an APFS
    /// drive the copy takes a moment and no room; on others it's gigabytes, so it runs off the main thread.)
    private func copy(_ drafter: String, from source: URL, to target: URL, for model: String) {
        receiving.insert(model)
        Task {
            let failure = await Task.detached { () -> String? in
                let partial = target.deletingLastPathComponent().appendingPathComponent(".dflash2-copying")
                do {
                    try? FileManager.default.removeItem(at: partial)
                    try FileManager.default.copyItem(at: source, to: partial)
                    try FileManager.default.moveItem(at: partial, to: target)
                    return nil
                } catch {
                    try? FileManager.default.removeItem(at: partial)
                    return error.localizedDescription
                }
            }.value
            receiving.remove(model)
            drafters[model] = nil
            if let failure { jobs[drafter]?.lastLine = "Drafter not copied into \(model): \(failure)" }
            await AppStore.shared.scan()
        }
    }

    /// Pauses a download; it shows "Pausing…" until Kapitsa has stopped, then "Paused".
    func pause(_ spec: String) {
        guard let state = jobs[spec]?.state, state == .preparing || state == .running else { return }
        jobs[spec]?.state = .pausing
        processes[spec]?.interrupt()
    }

    /// Before the app quits: pauses every download and waits (up to 10 s) for Kapitsa to stop, since a child
    /// process outlives the app and would keep writing unmanaged. Each resumes from its files on the next launch.
    func pauseAllAndWait() {
        for spec in jobs.keys where jobs[spec]?.state == .preparing || jobs[spec]?.state == .running {
            jobs[spec]?.state = .pausing
            processes[spec]?.interrupt()
        }
        for _ in 0..<100 where processes.values.contains(where: \.isRunning) { usleep(100_000) }
        for process in processes.values where process.isRunning { process.terminate() }
    }

    func dismiss(_ spec: String) { if processes[spec] == nil { jobs[spec] = nil } }

    /// Cancels a download and deletes what it has written: a running one is paused first and waited for (up to
    /// 10 s), then the model folder goes (`kapitsa rm`; a drafter's files straight from its folder).
    func cancel(_ spec: String) async throws {
        // A model's drafter downloads with it (startFiles, attached to the model): it goes too, or it would finish
        // in the downloads folder with no model to move into, and its attachment would stay in UserDefaults.
        // One that another model wants as well stays.
        if let drafter = attachedDrafter(of: spec) {
            if attachedModels(of: drafter) == [spec] { try await cancel(drafter) }
            drafters[spec] = nil
        }
        pause(spec)
        for _ in 0..<100 where processes[spec] != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
        if let process = processes[spec], process.isRunning { process.terminate() }
        if drafters.values.contains(spec) {
            // The folder is made only once the Hugging Face API call succeeds: a drafter still preparing, or one that
            // failed before that, has none, and its cancel must not fail (it would stop the model's cancel too).
            if let folder = jobs[spec]?.folder, FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
            jobs[spec] = nil
            drafters = drafters.filter { $0.value != spec }
        } else {
            try await delete(spec)
        }
    }

    /// Deletes a model Kapitsa downloaded (`kapitsa rm`).
    func delete(_ spec: String) async throws {
        let result = try await Kapitsa.run(["rm", spec], timeout: 120)
        if result.code != 0 { throw Kapitsa.Failure(errorDescription: result.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        jobs[spec] = nil
    }
}
