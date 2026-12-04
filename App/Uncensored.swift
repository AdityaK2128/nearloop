import Foundation

/// Uncensored models: abliterated, "heretic" and uncensored builds people upload to Hugging Face, which answer
/// without the refusals the original models were trained with. Nothing here names a model: the Hub's trending
/// list says which are popular, and the engines say which they run.
enum Uncensored {
    /// The words uploaders put in these models' names.
    static let terms = ["uncensored", "abliterated", "heretic"]
    /// How many the Kapitsa page shows. (Splash's shows one of each kind for its top pick, and one more.)
    static let shown = 3

    // MARK: Kapitsa (MLX)

    /// The Hub's trending MLX uploads named for any of `terms`, most trending first. Which of them Kapitsa runs,
    /// and which fit, the page decides with what it knows (`AppStore.compatible`). Empty when the Hub can't be reached.
    static func mlx() async -> [HuggingFace.Model] {
        var found: [String: HuggingFace.Model] = [:]
        await withTaskGroup(of: [HuggingFace.Model].self) { group in
            for term in terms { group.addTask { (try? await HuggingFace.search(term, sort: .trending)) ?? [] } }
            for await models in group {
                for model in models where (model.trendingScore ?? 0) > 0 { found[model.id] = model }
            }
        }
        return found.values.sorted { ($0.trendingScore ?? 0) > ($1.trendingScore ?? 0) }
    }

    // MARK: Splash (GGUF)

    /// A GGUF repository as the Hub lists it: what its first GGUF says it is.
    private struct Repository: Decodable {
        let id: String
        let trendingScore: Double?
        let gguf: Header?
        struct Header: Decodable {
            let architecture: String?
            /// Parameters, the model's own count.
            let total: Int64?
        }
    }

    /// What one of Splash's own models is, read from its repository on the Hub: an upload of the same
    /// architecture and about the same number of parameters is the same model, fine-tuned.
    private struct Shape { let family: String; let architecture: String; let parameters: Int64 }

    /// Builds of the models Splash suggests, trending on the Hub, each with its GGUF variants as Splash suggestions
    /// (`repo:VARIANT`), the memory each needs judged from Splash's own list. For the first model on Splash's list
    /// that has any, the most trending build of each kind (`terms`: uncensored, abliterated, heretic), since the
    /// kinds are made differently and one needn't trend to be good; then the most trending build of another model.
    /// Builds with a variant that fits come first. Empty when the Hub can't be reached.
    static func splash(_ suggestions: [Splash.Suggestion]) async -> [(name: String, variants: [Splash.Suggestion])] {
        let shapes = await shapes(of: suggestions)
        guard !shapes.isEmpty else { return [] }
        var found: [String: Repository] = [:]
        await withTaskGroup(of: [Repository].self) { group in
            for term in terms { group.addTask { (try? await ggufSearch(term)) ?? [] } }
            for await repositories in group {
                for repository in repositories where (repository.trendingScore ?? 0) > 0 { found[repository.id] = repository }
            }
        }
        let official = Set(suggestions.map { $0.repository.lowercased() })
        let matched = found.values
            .filter { !official.contains($0.id.lowercased()) }
            .sorted { ($0.trendingScore ?? 0) > ($1.trendingScore ?? 0) }
            .compactMap { repository -> (repository: Repository, family: String)? in
                shape(of: repository, in: shapes).map { (repository, $0.family) }
            }
        // Splash lists its models best first; the first with builds leads.
        var families: [String] = []
        for suggestion in suggestions where !families.contains(suggestion.name) { families.append(suggestion.name) }
        guard let lead = families.first(where: { family in matched.contains { $0.family == family } }) else { return [] }
        func kind(_ id: String) -> String? { terms.first { id.lowercased().contains($0) } }
        // A couple of each, in case one's files hold nothing Splash can select or nothing that fits.
        var candidates: [(repository: Repository, family: String)] = []
        for term in terms {
            candidates += matched.filter { $0.family == lead && kind($0.repository.id) == term }.prefix(2)
        }
        candidates += matched.filter { $0.family != lead }.prefix(4)
        // Each candidate's files, read together: about a dozen small requests.
        var listed: [String: [Splash.Suggestion]] = [:]
        await withTaskGroup(of: (String, [Splash.Suggestion]).self) { group in
            for (repository, family) in candidates {
                group.addTask { (repository.id, await variants(of: repository.id, family: family, among: suggestions)) }
            }
            for await (id, variants) in group where !variants.isEmpty { listed[id] = variants }
        }
        let usable = candidates.filter { listed[$0.repository.id] != nil }
        let fitting = usable.filter { listed[$0.repository.id]!.contains(where: \.fits) }
        let pool = fitting.isEmpty ? usable : fitting
        var picked: [String] = []
        for term in terms {
            if let best = pool.first(where: { $0.family == lead && kind($0.repository.id) == term }) { picked.append(best.repository.id) }
        }
        if let other = pool.first(where: { $0.family != lead }) { picked.append(other.repository.id) }
        return picked.map { id in (String(id.split(separator: "/").last ?? Substring(id)), listed[id]!) }
    }

    /// The architecture and parameter count of each family Splash suggests a GGUF of, from that GGUF's repository.
    private static func shapes(of suggestions: [Splash.Suggestion]) async -> [Shape] {
        var byRepository: [String: String] = [:]
        for suggestion in suggestions where suggestion.format == "GGUF" { byRepository[suggestion.repository] = suggestion.name }
        var shapes: [Shape] = []
        await withTaskGroup(of: Shape?.self) { group in
            for (repository, family) in byRepository {
                group.addTask {
                    guard let header = try? await ggufHeader(repository), let architecture = header.architecture,
                          let total = header.total, total > 0 else { return nil }
                    return Shape(family: family, architecture: architecture, parameters: total)
                }
            }
            for await shape in group { if let shape { shapes.append(shape) } }
        }
        return shapes
    }

    /// The family a repository is a build of: the same architecture, and parameters within 5% (a build that drops
    /// the model's MTP heads, say, has a few percent fewer).
    private static func shape(of repository: Repository, in shapes: [Shape]) -> Shape? {
        guard let architecture = repository.gguf?.architecture, let total = repository.gguf?.total, total > 0 else { return nil }
        return shapes
            .filter { $0.architecture == architecture && abs(Double(total - $0.parameters)) <= Double($0.parameters) * 0.05 }
            .min { abs($0.parameters - total) < abs($1.parameters - total) }
    }

    private static func ggufSearch(_ term: String) async throws -> [Repository] {
        var components = URLComponents(string: "https://huggingface.co/api/models")!
        components.queryItems = [URLQueryItem(name: "search", value: term), URLQueryItem(name: "filter", value: "gguf"),
                                 URLQueryItem(name: "sort", value: "trendingScore"), URLQueryItem(name: "direction", value: "-1"),
                                 URLQueryItem(name: "limit", value: "50")]
            + ["gguf", "trendingScore"].map { URLQueryItem(name: "expand[]", value: $0) }
        let (data, response) = try await URLSession.shared.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return try JSONDecoder().decode([Repository].self, from: data)
    }

    private static func ggufHeader(_ id: String) async throws -> Repository.Header? {
        var components = URLComponents(string: "https://huggingface.co/api/models/\(id)")!
        components.queryItems = [URLQueryItem(name: "expand[]", value: "gguf")]
        let (data, response) = try await URLSession.shared.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try JSONDecoder().decode(Repository.self, from: data).gguf
    }

    /// The repository's GGUF variants, named as Splash's installer selects them, smallest first.
    private static func variants(of id: String, family: String, among suggestions: [Splash.Suggestion]) async -> [Splash.Suggestion] {
        guard let url = URL(string: "https://huggingface.co/api/models/\(id)?blobs=true"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let files = ((object["siblings"] as? [[String: Any]]) ?? []).compactMap { sibling -> (String, Int64)? in
            guard let name = sibling["rfilename"] as? String else { return nil }
            return (name, Int64((sibling["size"] as? Int) ?? 0))
        }
        let targets = GGUFTargets(files)
        let owner = String(id.split(separator: "/").first ?? "")
        let sizes = suggestions.filter { $0.name == family && $0.format == "GGUF" }
        return targets.variants.map { variant, bytes in
            let gigabytes = Double(bytes + targets.projector) / 1e9
            return Splash.Suggestion(id: "\(id):\(variant)", name: family, memoryGB: memoryGB(gigabytes, sizes: sizes),
                                     downloadGB: Int(gigabytes.rounded(.up)),
                                     about: "An uncensored \(family), uploaded by \(owner).", estimated: true)
        }.sorted { $0.downloadGB < $1.downloadGB }
    }

    /// The memory a GGUF of this size needs, judged from the variants Splash itself suggests of the family: what
    /// Splash asks for the next larger one. Splash streams a mixture-of-experts model's experts from disk, so a
    /// family's need can be well under its download.
    static func memoryGB(_ gigabytes: Double, sizes: [Splash.Suggestion]) -> Int {
        if let next = sizes.filter({ Double($0.downloadGB) >= gigabytes }).min(by: { $0.downloadGB < $1.downloadGB }) {
            return next.memoryGB
        }
        // Larger than any Splash lists, or none listed: nothing says how much of it Splash leaves on disk, so it is
        // held to the size `Kapitsa.fitLabel` calls a fit, at least what Splash asks for its largest.
        let floor = sizes.map(\.memoryGB).max() ?? 0
        return max(floor, Int((gigabytes / 0.66).rounded(.up)))
    }
}

/// A repository's GGUF files as Splash's installer reads them (install/upstream.py): a variant is a model file at
/// the top, or the parts of one split file, named by what follows the words every such file shares
/// (`Model-Q4_K_M.gguf` is `:Q4_K_M`); or a folder of one split file, named by the folder. Vision projectors
/// (mmproj), MTP heads and importance matrices are never variants.
struct GGUFTargets {
    /// Variant and its size in bytes.
    private(set) var variants: [(String, Int64)] = []
    /// The vision projector Splash adds for a model that reads images; zero when the repository has none.
    private(set) var projector: Int64 = 0

    private static let split = try! NSRegularExpression(pattern: #"-(\d{5})-of-(\d{5})\.gguf$"#)

    init(_ files: [(String, Int64)]) {
        var whole: [String: Int64] = [:], parts: [String: [(Int, Int, Int64)]] = [:]
        var folders: [String: (name: String, files: [(String, Int64)])] = [:]
        var projectors: [(String, Int64)] = []
        for (name, bytes) in files where name.hasSuffix(".gguf") {
            let components = name.split(separator: "/", omittingEmptySubsequences: false)
            let file = String(components.last!)
            let stem = (file as NSString).deletingPathExtension.lowercased()
            if stem.contains("mmproj") {
                if components.count == 1 { projectors.append((file, bytes)) }
                continue
            }
            if components.count == 1 {
                guard !stem.hasPrefix("mtp-"), !stem.hasPrefix("imatrix") else { continue }
                if let (model, number, count) = Self.part(file) {
                    parts[model, default: []].append((number, count, bytes))
                } else {
                    whole[(file as NSString).deletingPathExtension] = bytes
                }
            } else if components.count == 2 {
                let folder = String(components[0])
                folders[folder.lowercased(), default: (folder, [])].files.append((file, bytes))
            }
        }
        // Root targets: a whole file before the split file of its name; a split file only with every part.
        var roots = whole
        for (model, pieces) in parts where roots[model] == nil && Self.complete(pieces.map { ($0.0, $0.1) }) {
            roots[model] = pieces.reduce(0) { $0 + $1.2 }
        }
        let names = roots.keys.sorted()
        let words = names.map { $0.split(separator: "-", omittingEmptySubsequences: false).map(String.init) }
        var shared = words.first?.count ?? 0
        for other in words.dropFirst() {
            shared = min(shared, zip(words[0], other).prefix { $0 == $1 }.count)
        }
        let folderNames = Set(folders.keys)
        /// The model file Splash selects for `:variant` (upstream.select_gguf): the one whose words after the shared
        /// ones are the variant; else, with no folder of that name, the only one ending in -variant.
        func selected(_ variant: String) -> String? {
            let wanted = variant.lowercased()
            let exact = zip(names, words).filter { $0.1.dropFirst(shared).joined(separator: "-").lowercased() == wanted }
            if exact.count == 1 { return exact[0].0 }
            if !exact.isEmpty || folderNames.contains(wanted) { return nil }
            let ending = names.filter { $0.lowercased().hasSuffix("-" + wanted) }
            return ending.count == 1 ? ending[0] : nil
        }
        // Files far smaller than the repository's largest are not the model: an adapter or a draft beside it.
        let largest = roots.values.max() ?? 0
        for (name, own) in zip(names, words) where roots[name]! * 10 >= largest {
            // The shortest ending of its name that selects it, as people write a variant: Q4_K_M, AD-IQ4_XS.
            let endings = (1...own.count).map { own.suffix($0).joined(separator: "-") }
            if let variant = endings.first(where: { !$0.contains(":") && selected($0) == name }) {
                variants.append((variant, roots[name]!))
            }
        }
        let taken = Set(variants.map { $0.0.lowercased() })
        for (key, folder) in folders where !taken.contains(key) && !folder.name.contains(":") {
            let found = folder.files.map { (Self.part($0.0), $0.1) }
            guard !found.isEmpty, found.allSatisfy({ $0.0 != nil }),
                  Set(found.map { $0.0!.model }).count == 1,
                  Self.complete(found.map { ($0.0!.number, $0.0!.count) }) else { continue }
            variants.append((folder.name, found.reduce(0) { $0 + $1.1 }))
        }
        // Splash prefers a BF16 projector, then F32, then F16; the name says which, usually.
        let preferred = ["bf16", "f32", "f16"].lazy.compactMap { kind in projectors.first { $0.0.lowercased().contains(kind) } }.first
        projector = (preferred ?? projectors.max { $0.1 < $1.1 })?.1 ?? 0
    }

    /// MODEL-0000K-of-0000N.gguf → (MODEL, K, N).
    private static func part(_ file: String) -> (model: String, number: Int, count: Int)? {
        let range = NSRange(file.startIndex..., in: file)
        guard let match = split.firstMatch(in: file, range: range),
              let number = Range(match.range(at: 1), in: file).flatMap({ Int(file[$0]) }),
              let count = Range(match.range(at: 2), in: file).flatMap({ Int(file[$0]) }),
              let whole = Range(match.range, in: file) else { return nil }
        return (String(file[..<whole.lowerBound]), number, count)
    }

    /// Every part from 1 to N, once.
    private static func complete(_ pieces: [(number: Int, count: Int)]) -> Bool {
        guard let count = pieces.first?.count, pieces.allSatisfy({ $0.count == count }) else { return false }
        return pieces.map(\.number).sorted() == Array(1...max(count, 1))
    }
}
