import SwiftUI

extension Splash {
    /// A model the Splash runtime suggests (its install/suggested-models.tsv, best first): what the Splash app offers too.
    struct Suggestion: Identifiable, Equatable {
        /// What `splash serve --model` takes: "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M".
        let id: String
        let name: String
        /// The smallest Mac memory, in GB, the variant is meant for.
        let memoryGB: Int
        /// Its download in whole GB: the model, its vision part and its DFlash2 draft.
        let downloadGB: Int
        let about: String
        /// Not on Splash's list: its memory is judged from the list's sizes for its family (`Uncensored.memoryGB`).
        var estimated = false
        /// A GGUF variant follows a colon; an MLX model is a whole repository.
        var format: String { id.contains(":") ? "GGUF" : "MLX" }
        /// The GGUF variant, or an MLX model's repository name.
        var variant: String { id.contains(":") ? String(id.split(separator: ":").last!) : String(id.split(separator: "/").last ?? Substring(id)) }
        var repository: String { String(id.split(separator: ":").first ?? Substring(id)) }
        var fits: Bool { Double(memoryGB) <= SystemMemory.totalGB.rounded() }
    }

    /// The models this runtime suggests, in its own order. Empty when it ships no list.
    static func suggestions(of runtime: Runtime) -> [Suggestion] {
        let file = runtime.root.appendingPathComponent("install/suggested-models.tsv")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 5, fields[0].contains("/"), let memory = Int(fields[2]), let size = Int(fields[3]) else { return nil }
            return Suggestion(id: fields[0], name: fields[1], memoryGB: memory, downloadGB: size, about: fields[4])
        }
    }

    private static let listLock = NSLock()
    private static var listed: (root: String, suggestions: [Suggestion])?

    /// The Mac memory Splash's own list means an installed model for: its variant's, or for a variant the list
    /// doesn't name, judged from the list's sizes for its family and format (`Uncensored.memoryGB`).
    static func listedMemoryGB(_ model: LocalModel) -> Int? {
        guard let runtime = Splash.runtime ?? Splash.findRuntime() else { return nil }
        listLock.lock()
        if listed?.root != runtime.root.path { listed = (runtime.root.path, suggestions(of: runtime)) }
        let suggestions = listed?.suggestions ?? []
        listLock.unlock()
        if let exact = suggestions.first(where: { $0.id == model.engineModel }) { return exact.memoryGB }
        let format = model.engineModel.contains(":") ? "GGUF" : "MLX"
        let sizes = suggestions.filter { $0.name == model.architecture && $0.format == format }
        guard !sizes.isEmpty else { return nil }
        return Uncensored.memoryGB(Double(model.size) / 1e9, sizes: sizes)
    }

    /// Per name, the variant Splash offers this Mac: the one meant for the most memory the Mac has (as the Splash app
    /// picks it), the larger download of two meant for the same memory.
    static func pick(_ variants: [Suggestion]) -> Suggestion? {
        variants.filter(\.fits).max { ($0.memoryGB, $0.downloadGB) < ($1.memoryGB, $1.downloadGB) }
    }
}

/// Downloads and removes Splash models with Splash's own installer (`install/models.py`), as the Splash app and
/// `splash serve` do: the files go where Splash keeps them, and the model shows in the Library under Splash.
@MainActor
final class SplashDownloads: ObservableObject {
    enum State: Equatable { case waiting, running, pausing, paused, failed(String), finished }

    struct Job {
        /// Speed is measured only while it runs: a pause or a restart starts it over.
        var state = State.waiting { didSet { if state != .running { speed = Throughput() } } }
        /// Bytes per repository the installer fetches (the model, its vision part, its draft).
        var repositories: [String: (done: Int64, total: Int64)] = [:] { didSet { speed.record(done) } }
        var speed = Throughput()
        /// "about 12 min left", while it runs and once its speed is known.
        var timeLeft: String? { state == .running ? speed.left(of: total) : nil }
        /// The suggestion's size, until the installer has said what it fetches.
        var estimate: Int64 = 0
        var message = ""
        var done: Int64 { repositories.values.reduce(0) { $0 + $1.done } }
        /// What Splash says it fetches once it has said; files already cached aren't fetched again, so the estimate
        /// can be well above it.
        var total: Int64 { repositories.isEmpty ? estimate : repositories.values.reduce(0) { $0 + $1.total } }
        var fraction: Double { total > 0 ? min(0.99, Double(done) / Double(total)) : 0 }
        var busy: Bool { [.waiting, .running, .pausing].contains(state) }
    }

    static let shared = SplashDownloads()
    @Published private(set) var jobs: [String: Job] = [:]
    @Published private(set) var removing: Set<String> = []
    private var processes: [String: Process] = [:]

    private func installer(_ runtime: Splash.Runtime, _ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = runtime.python
        process.arguments = ["-u", runtime.root.appendingPathComponent("install/models.py").path,
                             "--models", Splash.library] + arguments
        var environment = Splash.environment()
        environment["PYTHONPATH"] = runtime.root.path
        process.environment = environment
        process.currentDirectoryURL = runtime.root
        process.standardInput = FileHandle.nullDevice
        return process
    }

    /// Starts or resumes a download; Splash picks up from the files it already has.
    func start(_ model: String, estimateGB: Int = 0) {
        guard processes[model] == nil, jobs[model]?.busy != true else { return }
        guard let runtime = Splash.runtime ?? Splash.findRuntime() else {
            jobs[model, default: Job()].state = .failed("Splash isn’t installed on this Mac.")
            return
        }
        var job = jobs[model] ?? Job()
        job.state = .waiting
        job.message = ""
        if estimateGB > 0 { job.estimate = Int64(estimateGB) * 1_000_000_000 }
        jobs[model] = job
        let process = installer(runtime, ["--model", model, "prepare", "--json-progress"])
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let output = OutputLines()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            for line in output.add(handle.availableData) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                Task { @MainActor in self?.read(line, for: model) }
            }
        }
        process.terminationHandler = { [weak self] finished in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor in
                guard let self else { return }
                self.processes[model] = nil
                let status = finished.terminationStatus
                // On a drive where macOS leaves "._" files beside the ones Splash wrote, none may stay.
                SplashStorage.tidy()
                if status == 0 {
                    self.jobs[model]?.state = .finished
                    await AppStore.shared.scan()
                } else if self.jobs[model]?.state == .pausing || status == 130 || status == 143 {
                    self.jobs[model]?.state = .paused
                } else if case .failed = self.jobs[model]?.state {
                    // The installer's own error event already said why.
                } else {
                    let last = self.jobs[model]?.message ?? ""
                    self.jobs[model]?.state = .failed(last.isEmpty ? "Splash couldn’t download it (code \(status))." : last)
                }
            }
        }
        do {
            try process.run()
            processes[model] = process
        } catch {
            jobs[model]?.state = .failed(error.localizedDescription)
        }
    }

    /// One line of the installer's output: its JSON events (download, error, prepared), or a message of its own.
    private func read(_ line: String, for model: String) {
        guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let kind = event["event"] as? String else {
            let text = line.trimmingCharacters(in: .whitespaces)
            if !text.hasPrefix("error:") { jobs[model]?.message = text }
            return
        }
        switch kind {
        case "download":
            guard let repo = event["repo"] as? String else { return }
            let done = Int64((event["done"] as? NSNumber)?.int64Value ?? 0), total = Int64((event["total"] as? NSNumber)?.int64Value ?? 0)
            jobs[model]?.repositories[repo] = (done, total)
            if jobs[model]?.state == .waiting { jobs[model]?.state = .running }
            jobs[model]?.message = ""
        case "error":
            jobs[model]?.state = .failed((event["message"] as? String) ?? "Splash couldn’t download it.")
        default:
            break
        }
    }

    /// Stops a download; starting it again resumes it.
    func pause(_ model: String) {
        guard let process = processes[model], jobs[model]?.busy == true else { return }
        jobs[model]?.state = .pausing
        process.interrupt()
    }

    func dismiss(_ model: String) { if processes[model] == nil { jobs[model] = nil } }

    /// Before the app quits: stops every download (up to 10 s), each resumable on the next launch.
    func pauseAllAndWait() {
        for (model, process) in processes {
            jobs[model]?.state = .pausing
            process.interrupt()
        }
        for _ in 0..<100 where processes.values.contains(where: \.isRunning) { usleep(100_000) }
        for process in processes.values where process.isRunning { process.terminate() }
    }

    /// Removes a model Splash installed, with the downloaded files no other Splash model uses (Splash's own `remove`).
    func remove(_ model: String) async throws {
        guard let runtime = Splash.runtime ?? Splash.findRuntime() else {
            throw Kapitsa.Failure(errorDescription: "Splash isn’t installed on this Mac.")
        }
        removing.insert(model)
        defer { removing.remove(model) }
        let process = installer(runtime, ["--model", model, "remove"])
        let (status, output) = await Splash.collect(process)
        guard let status else { throw Kapitsa.Failure(errorDescription: output) }
        if status != 0 {
            let lines = output.split(separator: "\n").map(String.init)
            let message = lines.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
                .first { $0["event"] as? String == "error" }?["message"] as? String
            throw Kapitsa.Failure(errorDescription: message ?? lines.last ?? "Splash couldn’t remove it.")
        }
        jobs[model] = nil
        await AppStore.shared.scan()
    }
}

/// A program's output as whole lines, however its pieces arrive.
final class OutputLines: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    /// The lines `data` completes; what follows the last of them waits for more.
    func add(_ data: Data) -> [String] {
        lock.withLock {
            pending += data
            guard let end = pending.lastIndex(of: UInt8(ascii: "\n")) else { return [] }
            let whole = pending[..<end]
            pending = Data(pending[(end + 1)...])
            return String(decoding: whole, as: UTF8.self).components(separatedBy: "\n")
        }
    }
}

/// Discover's Splash page: the models the installed Splash suggests, downloaded and removed with Splash itself.
struct SplashSection: View {
    @ObservedObject var store = AppStore.shared
    @ObservedObject var downloads = SplashDownloads.shared
    @ObservedObject private var installer = SplashEngineInstaller.shared
    @ObservedObject private var newest = SplashNewest.shared
    @State private var runtime: Splash.Runtime?
    @State private var runs = true
    /// Why its engine can't run here, in its own words (`Splash.deviceProblem`).
    @State private var deviceProblem: String?
    /// It gave no answer in time, so whether it runs here isn't known (`Splash.silent`).
    @State private var silent = false
    @State private var suggestions: [Splash.Suggestion] = []
    @State private var checked = false
    @State private var other = ""
    /// Trending uncensored builds of the models Splash suggests (`Uncensored.splash`).
    @State private var uncensored: [(name: String, variants: [Splash.Suggestion])] = []
    @State private var lookingForUncensored = false
    /// The oQh builds this Splash runs (`SplashOQh`), and what its engine reads of oQh.
    @State private var oqh: [SplashOQh.Build] = []
    @State private var oqhSupport: SplashOQh.Support?

    /// Names in the order Splash lists them, each with its variants.
    private var groups: [(name: String, variants: [Splash.Suggestion])] { SplashNewest.groups(suggestions) }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.section) {
            if !checked {
                ProgressView("Looking for Splash…").frame(maxWidth: .infinity).padding(40)
            } else if runtime == nil {
                notInstalled
            } else if !runs, silent {
                HStack {
                    Label("Splash \(runtime!.version) didn’t answer in time. The Mac may be busy.", systemImage: "clock")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Check Again") { checked = false; Splash.askAgain(); Task { await look() } }.controlSize(.small)
                }.card()
            } else if !runs {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Splash \(runtime!.version) is installed but can’t run on this Mac, so its models can’t load here.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    if let deviceProblem {
                        Text(deviceProblem).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // The engine names the rule it applied: a GPU too old for it, rather than macOS.
                    if deviceProblem?.contains("gpu_family") == true {
                        Text("On an M1 or M2 Mac, Nearloop runs the unofficial M1/M2 build of Splash once it’s installed with its own installer, or a Splash folder chosen in Settings › Engine.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }.card()
            } else {
                if !others.isEmpty { otherDownloads }
                SplashNewestSection()
                if suggestions.isEmpty {
                    Text("This Splash (\(runtime!.version)) ships no list of suggested models. Download one by its Hugging Face ID below.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    // Splash lists its models best first: the first is its top pick, shown on its own.
                    if let top = groups.first {
                        VStack(alignment: .leading, spacing: 14) {
                            SectionHeader(title: "Splash’s Top Pick", detail: "First on Splash \(runtime!.version)’s list")
                            SplashModelCard(name: top.name, variants: top.variants)
                        }
                    }
                    if lookingForUncensored {
                        VStack(alignment: .leading, spacing: 14) {
                            SectionHeader(title: "Uncensored", detail: "Looking on Hugging Face for uncensored, abliterated and heretic builds…")
                            ProgressView().controlSize(.small)
                        }
                    } else if !uncensored.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            SectionHeader(title: "Uncensored",
                                          detail: "The most trending uncensored, abliterated and heretic builds of Splash’s top pick, and of another model it serves · they answer without the original model’s refusals")
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 400), spacing: 16, alignment: .top)], alignment: .leading, spacing: 16) {
                                ForEach(uncensored, id: \.name) { group in SplashModelCard(name: group.name, variants: group.variants) }
                            }
                            Text("Uploaded by people on Hugging Face, not by Splash or the model’s makers. Memory needs are judged from Splash’s own sizes for each model; Splash checks the files before it downloads them.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if groups.count > 1 {
                        VStack(alignment: .leading, spacing: 14) {
                            SectionHeader(title: "More from Splash",
                                          detail: "Splash \(runtime!.version)’s own picks, best first · download sizes include the vision part and the DFlash2 draft")
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 400), spacing: 16, alignment: .top)], alignment: .leading, spacing: 16) {
                                // The newest shows at the top of Discover already.
                                ForEach(groups.dropFirst().filter { $0.name != newest.model?.name }, id: \.name) { group in
                                    SplashModelCard(name: group.name, variants: group.variants)
                                }
                            }
                        }
                    }
                }
                if let oqhSupport, !oqh.isEmpty { SplashOQhSection(builds: oqh, support: oqhSupport, version: runtime!.version) }
                byID
                Text("Splash keeps its models in \((Splash.library as NSString).abbreviatingWithTildeInPath), with their files in \(SplashMover.short(SplashStorage.current)) (Settings › Storage). Downloaded models appear in Library › Splash.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { await look() }
        .onChange(of: installer.changes) { _, _ in checked = false; Task { await look() } }
    }

    private func look() async {
        let found = await Task.detached { () -> (Splash.Runtime?, Bool, [Splash.Suggestion], String?, Bool) in
            guard let runtime = Splash.findRuntime() else { return (nil, false, [], nil, false) }
            let runs = !Splash.families(of: runtime).isEmpty
            return (runtime, runs, Splash.suggestions(of: runtime), Splash.deviceProblem(of: runtime), Splash.silent(runtime))
        }.value
        (runtime, runs, suggestions, deviceProblem, silent) = found
        checked = true
        if runs, let runtime, oqh.isEmpty {
            let (support, served) = await Task.detached { (SplashOQh.support(of: runtime), Array(Splash.families(of: runtime).keys)) }.value
            oqhSupport = support
            if let support { oqh = await SplashOQh.builds(support: support, served: served, suggestions: suggestions) }
        }
        if runs, !suggestions.isEmpty, uncensored.isEmpty {
            lookingForUncensored = true
            uncensored = await Uncensored.splash(suggestions)
            lookingForUncensored = false
        }
    }

    private var notInstalled: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Splash isn’t installed").font(.headline)
            Text("Splash is a second engine Nearloop can run, with its own models. Nearloop can install Splash’s engine for you, and keeps it up to date with Splash’s releases. Its models then download here.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SplashInstallControls()
            HStack(spacing: 6) {
                Text("Already use the Splash app or Homebrew’s splash? Nearloop uses that one instead.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Check Again") { checked = false; Task { await look() } }.controlSize(.small)
            }
        }.card()
    }

    /// Downloads of models not on Splash's list, started by ID: shown here, since no card shows them.
    private var others: [String] {
        let listed = Set((suggestions + uncensored.flatMap(\.variants)).map(\.id) + oqh.map(\.id))
        return downloads.jobs.keys.filter { !listed.contains($0) && downloads.jobs[$0]?.state != .finished }.sorted()
    }

    private var otherDownloads: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Downloads").font(.headline)
            ForEach(others, id: \.self) { model in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(model).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        SplashDownloadAction(model: model, estimateGB: 0)
                    }
                    if let job = downloads.jobs[model] { SplashProgress(job: job) }
                }
            }
        }.card()
    }

    /// Any model Splash can serve, by its Hugging Face ID.
    private var byID: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Another Model", detail: "Any model of a family Splash serves, by its Hugging Face ID, in a format this Splash loads; it checks before downloading")
            HStack(spacing: 10) {
                TextField("owner/repo:VARIANT for a GGUF, owner/repo for MLX and other formats", text: $other)
                    .textFieldStyle(.roundedBorder).font(.callout.monospaced())
                    .onSubmit(download)
                Button("Download", action: download).disabled(!valid)
            }
            Text("Splash checks the model and says so if it can’t serve it.").font(.caption).foregroundStyle(.secondary)
        }.card()
    }

    private var trimmed: String { other.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        let repo = trimmed.split(separator: ":").first.map(String.init) ?? ""
        return HuggingFace.repositoryID(repo) == repo && repo.contains("/") && !trimmed.contains(" ")
    }

    private func download() {
        guard valid else { return }
        downloads.start(trimmed)
        other = ""
    }
}

/// One model Splash suggests, with its variants: the one for this Mac first, the rest on request.
struct SplashModelCard: View {
    let name: String
    let variants: [Splash.Suggestion]
    @ObservedObject var store = AppStore.shared
    @ObservedObject var downloads = SplashDownloads.shared
    @State private var expanded = false

    private var pick: Splash.Suggestion? { Splash.pick(variants) }

    private func row(_ variant: Splash.Suggestion) -> LocalModel? {
        store.models.first { $0.engine == .splash && $0.engineModel == variant.id }
    }

    /// Installed with all its files: one whose files have left the Hugging Face cache downloads again.
    private func installed(_ variant: Splash.Suggestion) -> Bool { row(variant).map { $0.status != .incomplete } ?? false }

    private var visible: [Splash.Suggestion] {
        expanded ? variants : variants.filter { $0 == pick || installed($0) || downloads.jobs[$0.id] != nil }
    }

    /// Variants of the same repositories Splash installed though its list doesn't name them (another quantization
    /// picked by ID, or by the Splash app): shown here so the card doesn't offer a model that is already on the Mac.
    private var otherInstalled: [LocalModel] {
        let repositories = Set(variants.map { $0.repository.lowercased() }), listed = Set(variants.map(\.id))
        return store.models.filter { model in
            guard model.engine == .splash, !listed.contains(model.engineModel),
                  let repository = model.engineModel.split(separator: ":").first else { return false }
            return repositories.contains(repository.lowercased())
        }.sorted { $0.engineModel < $1.engineModel }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(name).font(.headline)
                Spacer()
                Badge(text: "Splash", color: Engine.splash.tint)
            }
            Text(variants.first?.about ?? "").font(.callout).foregroundStyle(.secondary)
            if let page = URL(string: "https://huggingface.co/\((pick ?? variants[0]).repository)") {
                Link("Model card ↗", destination: page).font(.caption).help(page.absoluteString)
            }
            Divider()
            if visible.isEmpty && otherInstalled.isEmpty {
                Text("Every variant needs more memory than this Mac has (\(Int(SystemMemory.totalGB.rounded())) GB).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 12) {
                ForEach(visible) { variant in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(variant.variant).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                    Badge(text: variant.format)
                                    if variant == pick { Text("for this Mac").font(.caption2).foregroundStyle(.tertiary) }
                                }
                                HStack(spacing: 10) {
                                    Text("\(variant.downloadGB) GB download").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                    HStack(spacing: 5) {
                                        Circle().fill(variant.fits ? Color.green : Color.red).frame(width: 6, height: 6)
                                        Text(variant.fits ? "Fits" : "Needs \(variant.memoryGB) GB").font(.caption).foregroundStyle(.secondary)
                                    }.help((variant.estimated ? "About \(variant.memoryGB) GB of memory, judged from the sizes Splash gives for \(variant.name)." : "Splash means it for Macs with \(variant.memoryGB) GB of memory or more.") + " This Mac has \(Int(SystemMemory.totalGB.rounded())) GB.")
                                }
                            }
                            Spacer(minLength: 8)
                            if installed(variant) {
                                SplashInstalledAction(model: variant.id)
                            } else {
                                SplashDownloadAction(model: variant.id, estimateGB: variant.downloadGB, again: row(variant) != nil)
                            }
                        }
                        if !installed(variant), let job = downloads.jobs[variant.id], job.state != .finished { SplashProgress(job: job) }
                    }
                }
                ForEach(otherInstalled, id: \.id) { model in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(Splash.Suggestion(id: model.engineModel, name: name, memoryGB: 0, downloadGB: 0, about: "").variant)
                                    .font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                                Badge(text: model.format)
                            }
                            Text(model.drive.map { "On \($0.name), which " + ($0.disconnected ? "isn’t connected" : "can’t be read") }
                                 ?? (model.status == .incomplete ? "Some files are missing" : String(format: "%.1f GB on disk", Double(model.size) / 1e9)))
                                .font(.caption).monospacedDigit().foregroundStyle(model.drive == nil ? Color.secondary : Color.orange)
                        }
                        Spacer(minLength: 8)
                        if let trouble = model.drive {
                            // Its files are still there; downloading them again onto that drive won't help.
                            Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(.orange).help(trouble.summary + " " + trouble.advice)
                        } else if model.status == .incomplete {
                            SplashDownloadAction(model: model.engineModel, estimateGB: 0, again: true)
                        } else {
                            SplashInstalledAction(model: model.engineModel)
                        }
                    }
                }
            }
            if variants.count > visible.count || expanded {
                Button(expanded ? "Show Less" : "Show All Variants (\(variants.count))") { withAnimation(.snappy) { expanded.toggle() } }
                    .buttonStyle(.link).font(.caption)
            }
        }.card()
    }
}

/// Download, Pause, Resume or Retry for a Splash model not yet installed.
struct SplashDownloadAction: View {
    let model: String
    let estimateGB: Int
    /// Installed once, with files that have gone since.
    var again = false
    @ObservedObject var store = AppStore.shared
    @ObservedObject var downloads = SplashDownloads.shared

    /// The trouble with the drive its files are on, if it's installed on one that can't be reached now.
    private var trouble: DriveTrouble? { store.models.first { $0.engine == .splash && $0.engineModel == model }?.drive }

    var body: some View {
        switch downloads.jobs[model]?.state {
        case nil, .finished?:
            if let trouble {
                SplashAwayLabel(trouble: trouble)
            } else {
                Button(again ? "Download Again" : "Download") { downloads.start(model, estimateGB: estimateGB) }
                    .help(again ? "Some of its files are no longer on this Mac. Splash downloads them again." : "Download it with Splash.")
            }
        case .waiting?, .running?:
            Button("Pause") { downloads.pause(model) }
        case .pausing?:
            Button("Pausing…") {}.disabled(true)
        case .paused?:
            HStack(spacing: 6) {
                Button("Resume") { downloads.start(model, estimateGB: estimateGB) }
                Button { downloads.dismiss(model) } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                    .help("Remove from this list. The files downloaded so far are kept, so downloading it again picks up where it stopped.")
            }
        case .failed?:
            HStack(spacing: 6) {
                Button("Retry") { downloads.start(model, estimateGB: estimateGB) }
                Button { downloads.dismiss(model) } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                    .help("Remove from this list.")
            }
        }
    }
}

/// In place of a download, for a model whose files are on a drive that isn't connected or can't be read: they are
/// still there, and nothing needs downloading again.
struct SplashAwayLabel: View {
    let trouble: DriveTrouble

    var body: some View {
        Label(trouble.short, systemImage: "externaldrive.badge.exclamationmark")
            .font(.caption).foregroundStyle(.orange).lineLimit(2)
            .help("This model’s files are on \(trouble.name). " + trouble.advice)
    }
}

/// An installed Splash model's row: Installed, Load (at the context last chosen for it) and Remove.
struct SplashInstalledAction: View {
    let model: String
    /// Off where the card recommends the model: removing belongs on the model's own card and in the Library.
    var removable = true
    @ObservedObject var store = AppStore.shared
    @ObservedObject var server = ServerController.shared
    @ObservedObject var downloads = SplashDownloads.shared
    @State private var confirming = false
    @State private var error: String?

    private var row: LocalModel? { store.models.first { $0.engine == .splash && $0.engineModel == model } }
    private var serving: Bool { row != nil && server.record?.modelPath == row?.path && server.phase != .stopped }

    var body: some View {
        HStack(spacing: 8) {
            Label("Installed", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green).labelStyle(.titleAndIcon)
            if let row, row.status != .incomplete {
                Button(serving ? "Loaded" : "Load") { store.load(row, context: Prefs.context(for: row)) }
                    .disabled(serving || !server.canLoad)
                    .help(serving ? "It’s the model loaded now." : "Load it with Splash, at the context it last loaded with.")
            }
            if downloads.removing.contains(model) {
                ProgressView().controlSize(.small)
            } else if removable {
                Button("Remove") { confirming = true }
                    .disabled(serving)
                    .help(serving ? "Stop the model before removing it." : "Delete it from Splash, with the downloaded files no other Splash model uses.")
            }
        }
        .confirmationDialog("Remove \(model)?", isPresented: $confirming) {
            Button("Remove", role: .destructive) {
                Task {
                    do { try await downloads.remove(model) } catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text("Splash deletes the model and the downloaded files no other Splash model uses. Downloading it again takes the full download.")
        }
        .alert("Couldn’t Remove It", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}

/// A Splash download's bar and status; nothing once it has finished, since the row then says Installed.
struct SplashProgress: View {
    let job: SplashDownloads.Job

    var body: some View {
        if job.state != .finished {
            HStack(spacing: 10) {
                ProgressView(value: job.fraction)
                Text(job.status).font(.caption).monospacedDigit().foregroundStyle(job.state.isFailure ? .orange : .secondary)
                    .lineLimit(2).truncationMode(.tail).help(job.status).frame(width: 230, alignment: .trailing)
            }
        }
    }
}

extension SplashDownloads.Job {
    var status: String {
        switch state {
        case .waiting: return message.isEmpty ? "Starting…" : message
        case .pausing: return "Pausing…"
        case .paused: return "Paused"
        case .failed(let why): return why
        case .finished: return "Installed"
        case .running:
            let fetched = String(format: "%.1f", Double(done) / 1e9), size = String(format: "%.1f GB", Double(total) / 1e9)
            let progress = total > 0 ? String(format: "%.0f%% · %@ of %@", fraction * 100, fetched, size) : "\(fetched) GB"
            return [progress, timeLeft].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// The newest model on the installed Splash's own list, for the top of Discover while it is new: the name whose
/// Hugging Face repositories appeared most recently, within `days`, among those with a variant for this Mac. Its date is
/// its earliest repository's, when the model first appeared. Splash's top pick is left out: "Recommended for Your Mac"
/// shows it already. Nothing when Splash isn't installed or can't run here, or the Hub can't be reached; it drops off
/// by itself once `days` have passed, or when a newer model reaches the list. Read once per Splash install.
@MainActor
final class SplashNewest: ObservableObject {
    struct Model: Equatable {
        let name: String
        let variants: [Splash.Suggestion]
        let appeared: Date
    }

    static let shared = SplashNewest()
    nonisolated static let days = 30
    @Published private(set) var model: Model?
    private var readFor = -1

    func refresh() async {
        let changes = SplashEngineInstaller.shared.changes
        guard readFor != changes else { return }
        readFor = changes
        let groups = await Task.detached { () -> [(name: String, variants: [Splash.Suggestion])] in
            guard let runtime = Splash.runtime ?? Splash.findRuntime(), !Splash.families(of: runtime).isEmpty else { return [] }
            return Self.groups(Splash.suggestions(of: runtime))
        }.value
        let candidates = groups.dropFirst().filter { Splash.pick($0.variants) != nil }
        let repositories = Set(candidates.flatMap { $0.variants.map(\.repository) })
        var created: [String: Date] = [:]
        await withTaskGroup(of: (String, Date?).self) { tasks in
            for repository in repositories {
                tasks.addTask { (repository, try? await HuggingFace.model(repository)?.created) }
            }
            for await (repository, date) in tasks { if let date { created[repository] = date } }
        }
        model = Self.newest(groups, created: created, now: Date())
    }

    /// Splash's list grouped by name, in its order (best first).
    nonisolated static func groups(_ list: [Splash.Suggestion]) -> [(name: String, variants: [Splash.Suggestion])] {
        var order: [String] = [], byName: [String: [Splash.Suggestion]] = [:]
        for suggestion in list {
            if byName[suggestion.name] == nil { order.append(suggestion.name) }
            byName[suggestion.name, default: []].append(suggestion)
        }
        return order.map { ($0, byName[$0]!) }
    }

    /// The newest name after the first (Splash's top pick) with a variant for this Mac that appeared within `days`.
    nonisolated static func newest(_ groups: [(name: String, variants: [Splash.Suggestion])], created: [String: Date], now: Date,
                                   fits: ([Splash.Suggestion]) -> Bool = { Splash.pick($0) != nil }) -> Model? {
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        return groups.dropFirst().compactMap { group -> Model? in
            guard fits(group.variants),
                  let appeared = group.variants.compactMap({ created[$0.repository] }).min(), appeared >= since else { return nil }
            return Model(name: group.name, variants: group.variants, appeared: appeared)
        }.max { $0.appeared < $1.appeared }
    }
}

/// The top of Splash's page in Discover: the newest model Splash runs (`SplashNewest`), while it is new.
/// The page reads it (`readsSplashNewest`): this is empty until then, and an empty view runs no task.
struct SplashNewestSection: View {
    @ObservedObject private var newest = SplashNewest.shared

    var body: some View {
        if let model = newest.model {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Just Released",
                              detail: "The newest model on Splash’s list, out \(Self.age(model.appeared))")
                SplashModelCard(name: model.name, variants: model.variants)
            }
        }
    }

    /// "today", "yesterday", "5 days ago".
    nonisolated static func age(_ date: Date, now: Date = Date()) -> String {
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: date), to: Calendar.current.startOfDay(for: now)).day ?? 0
        return days <= 0 ? "today" : days == 1 ? "yesterday" : "\(days) days ago"
    }
}

extension SplashDownloads.State {
    var isFailure: Bool { if case .failed = self { return true }; return false }
}

/// Splash's top pick for this Mac, for "Recommended for Your Mac": the first name on the installed Splash's own list,
/// by its variant meant for this Mac's memory (`Splash.pick`). Nil when Splash isn't installed, can't run here, or
/// none of that name's variants fits. Read once per Splash install (its family report runs a process).
@MainActor
final class SplashTopPick: ObservableObject {
    static let shared = SplashTopPick()
    @Published private(set) var pick: Splash.Suggestion?
    /// Known, so the card doesn't switch from Kapitsa's pick to Splash's under the reader.
    @Published private(set) var checked = false
    private var readFor = -1

    func refresh() async {
        let changes = SplashEngineInstaller.shared.changes
        guard readFor != changes else { return }
        readFor = changes
        pick = await Task.detached { () -> Splash.Suggestion? in
            guard let runtime = Splash.runtime ?? Splash.findRuntime(), !Splash.families(of: runtime).isEmpty else { return nil }
            let list = Splash.suggestions(of: runtime)
            guard let name = list.first?.name else { return nil }
            return Splash.pick(list.filter { $0.name == name })
        }.value
        checked = true
    }
}

/// "Recommended for Your Mac": Splash's top pick when Splash is installed and it fits this Mac, else the pick from
/// Kapitsa's catalog (`AppStore.recommended`).
/// On Home (`hidesOwned`) it shows nothing once any build of the model it recommends is on this Mac, whatever state it's in.
struct RecommendedForMac: View {
    @ObservedObject var store = AppStore.shared
    @ObservedObject var splash = SplashTopPick.shared
    var hidesOwned = false

    var body: some View {
        if hidesOwned, Self.ownsRecommended(store: store, splash: splash) {
            EmptyView()
        } else if let pick = splash.pick {
            SplashRecommendedCard(pick: pick)
        } else if splash.checked, let pick = store.recommended, let family = store.catalog.first(where: { $0.id == pick.family }) {
            RecommendedCard(family: family, variant: pick)
        }
    }

    /// The family it recommends, once known: Splash's top pick's, else that of Kapitsa's catalog pick.
    static func family(store: AppStore, splash: SplashTopPick) -> String? {
        if let pick = splash.pick { return pick.name }
        guard splash.checked, let pick = store.recommended else { return nil }
        return store.catalog.first { $0.id == pick.family }?.title
    }

    /// Whether a build of the model it recommends is on this Mac already.
    static func ownsRecommended(store: AppStore, splash: SplashTopPick) -> Bool {
        family(store: store, splash: splash).map(store.hasModel(ofFamily:)) ?? false
    }
}

extension View {
    /// Reads Splash's top pick for `RecommendedForMac`, again whenever Splash is installed or updated. On the page
    /// rather than the card, which is empty until it is read (and an empty view runs no task).
    func readsSplashTopPick() -> some View {
        modifier(SplashTopPickReader())
    }
}

/// On Kapitsa's page, under "Recommended for Your Mac": the newest model Splash runs, in one line, opening Splash's
/// page (where its card is) when clicked. Nothing while there is none.
struct SplashNewestBanner: View {
    @ObservedObject private var newest = SplashNewest.shared
    @ObservedObject var store = AppStore.shared
    @AppStorage("discoverEngine") private var engine = Engine.kapitsa
    @State private var hovering = false

    var body: some View {
        if let model = newest.model {
            let installed = store.models.contains { $0.engine == .splash && $0.status != .incomplete && $0.architecture == model.name }
            HStack(alignment: .center, spacing: 18) {
                Image(systemName: "sparkles").font(.title2).foregroundStyle(Engine.splash.tint)
                    .frame(width: 48, height: 48).background(Circle().fill(Engine.splash.tint.opacity(0.14)))
                VStack(alignment: .leading, spacing: 5) {
                    Text("Just Released").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(model.name).font(.title3.weight(.semibold))
                        Badge(text: "Splash")
                    }
                    Text("\(model.variants.first?.about.isEmpty == false ? model.variants[0].about + " · " : "")Out \(SplashNewestSection.age(model.appeared)), run by Splash")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 16)
                if installed {
                    Label("Installed", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                }
                Button { open() } label: { Label("View in Splash", systemImage: "chevron.right").labelStyle(.titleAndIcon) }
                    .help("Open Splash’s models, where \(model.name) can be downloaded or loaded.")
            }
            .card(padding: 22)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Engine.splash.tint.opacity(hovering ? 0.5 : 0), lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture { open() }
            .onHover { hovering = $0 }
        }
    }

    private func open() { withAnimation(.snappy) { engine = .splash } }
}

extension View {
    /// Reads the newest model Splash runs for `SplashNewestSection`, again whenever Splash is installed or updated.
    func readsSplashNewest() -> some View {
        modifier(SplashNewestReader())
    }
}

private struct SplashNewestReader: ViewModifier {
    @ObservedObject private var installer = SplashEngineInstaller.shared
    func body(content: Content) -> some View {
        content.task(id: installer.changes) { await SplashNewest.shared.refresh() }
    }
}

private struct SplashTopPickReader: ViewModifier {
    @ObservedObject private var installer = SplashEngineInstaller.shared
    func body(content: Content) -> some View {
        content.task(id: installer.changes) { await SplashTopPick.shared.refresh() }
    }
}

private struct SplashRecommendedCard: View {
    let pick: Splash.Suggestion
    @ObservedObject var store = AppStore.shared
    @ObservedObject var downloads = SplashDownloads.shared

    /// A build of the pick already here: the one Splash last loaded or was chosen with, else the pick's own variant,
    /// else the largest. Load it rather than download another.
    private var installed: LocalModel? { build { $0.status != .incomplete } }

    /// Else a build of it on a drive that can't be reached now: connecting the drive brings it back.
    private var away: LocalModel? { build { $0.drive != nil } }

    private func build(where wanted: (LocalModel) -> Bool) -> LocalModel? {
        let builds = store.models.filter { $0.engine == .splash && $0.architecture == pick.name && wanted($0) }
        let last = Prefs.lastModelByEngine[Engine.splash.rawValue]
        return builds.first { $0.path == last } ?? builds.first { $0.engineModel == pick.id } ?? builds.max { $0.size < $1.size }
    }

    var body: some View {
        let here = installed, away = here == nil && downloads.jobs[pick.id] == nil ? away : nil
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 18) {
                Image(systemName: "star.fill").font(.title2).foregroundStyle(.yellow)
                    .frame(width: 48, height: 48).background(Circle().fill(Color.yellow.opacity(0.14)))
                VStack(alignment: .leading, spacing: 5) {
                    Text("Recommended for Your Mac").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(pick.name).font(.title3.weight(.semibold))
                        if let build = here ?? away {
                            Text(Splash.Suggestion(id: build.engineModel, name: pick.name, memoryGB: 0, downloadGB: 0, about: "").variant)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(pick.variant) · \(pick.downloadGB) GB download").foregroundStyle(.secondary).monospacedDigit()
                        }
                        Badge(text: "Splash")
                    }
                    Text("\(pick.about.isEmpty ? "" : pick.about + " · ")Splash’s top pick, run by Splash").font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 16)
                if let here {
                    SplashInstalledAction(model: here.engineModel, removable: false)
                } else if let trouble = away?.drive {
                    SplashAwayLabel(trouble: trouble)
                } else {
                    SplashDownloadAction(model: pick.id, estimateGB: pick.downloadGB).controlSize(.large)
                }
            }
            if here == nil, let job = downloads.jobs[pick.id] { SplashProgress(job: job) }
        }.card(padding: 22)
    }
}
