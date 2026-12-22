import SwiftUI

struct HomeView: View {
    @ObservedObject var store = AppStore.shared
    @ObservedObject var server = ServerController.shared
    @AppStorage(Prefs.macMonitoringKey, store: Prefs.defaults) private var macMonitoring = true

    var body: some View {
        PageScaffold(title: "Nearloop", subtitle: "Local models for your coding agents, on your Mac. Powered by \(poweredBy).") {
            if let problem = Kapitsa.storageProblem() {
                Label(problem, systemImage: "lock.trianglebadge.exclamationmark").foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true).card()
            }
            ServerCard(store: store, server: server)
            HomeDownloads()
            SplashUpdateCard()
            if store.runnable.isEmpty && !store.scanning {
                // Models on a drive that can't be reached now aren't gone: say so instead of offering a download.
                if store.driveTroubles.isEmpty { GetStarted(store: store) } else { ModelsOnDrive(store: store) }
            }
            if macMonitoring {
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeader(title: "System", detail: SystemSensors.machine) { SystemShowMenu() }
                    SystemCard()
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Coding Agents", detail: agentDetail) {
                    Button("All Agents") { store.page = .agents }.buttonStyle(.link)
                }
                if let launching = store.launching {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(launching).foregroundStyle(.secondary) }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 14)], spacing: 14) {
                    ForEach(homeAgents) { AgentLaunchTile(agent: $0, store: store) }
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Activity")
                TodayCard(store: store).card()
            }
            ConnectCard(server: server).card()
        }
        .readsSplashTopPick()
    }

    /// The installed agents; until one is, the first four to set up.
    private var homeAgents: [AgentInfo] {
        let installed = store.agentCatalog.filter { store.agents[$0.id] != nil }
        return installed.isEmpty ? Array(store.agentCatalog.prefix(4)) : installed
    }

    private var agentDetail: String {
        if server.phase == .ready, let record = server.record { return "Connected to \(record.modelName)" }
        if server.phase == .external { return "Connected to \(Offload.shared.externalName)" }
        if let model = store.agentModel { return "Default model: \(model.nameWithEngine)" }
        return "Requires a downloaded model"
    }
}

extension HomeView {
    /// The bundled Kapitsa, and every other engine with a model ready to load.
    private var poweredBy: String {
        Engines.list(Engine.allCases.filter { $0 == .kapitsa || store.engines.contains($0) }.map(\.name))
    }
}

/// Every model download not yet finished, Kapitsa's and Splash's, wherever it was started: its progress, the time
/// left once its speed is known, and Pause or Resume. Nothing when there are none.
private struct HomeDownloads: View {
    @ObservedObject var kapitsa = Downloads.shared
    @ObservedObject var splash = SplashDownloads.shared
    @ObservedObject var store = AppStore.shared

    private var kapitsaJobs: [Downloads.Job] {
        kapitsa.jobs.values.filter { $0.state != .finished }.sorted { $0.title < $1.title }
    }

    private var splashJobs: [(model: String, job: SplashDownloads.Job)] {
        splash.jobs.filter { $0.value.state != .finished }.map { ($0.key, $0.value) }.sorted { $0.model < $1.model }
    }

    var body: some View {
        if !kapitsaJobs.isEmpty || !splashJobs.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Downloads") {
                    Button("Discover") { store.page = .discover }.buttonStyle(.link)
                }
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(kapitsaJobs) { job in
                        row(job.title, engine: "Kapitsa", fraction: job.fraction, status: status(job), failed: job.state.isFailure) { action(job) }
                    }
                    ForEach(splashJobs, id: \.model) { item in
                        row(item.model, engine: "Splash", fraction: item.job.fraction, status: item.job.status, failed: item.job.state.isFailure) {
                            SplashDownloadAction(model: item.model, estimateGB: 0)
                        }
                    }
                }.card()
            }
        }
    }

    private func row(_ id: String, engine: String, fraction: Double, status: String, failed: Bool,
                     @ViewBuilder action: () -> some View) -> some View {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(parts.last ?? id).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                if parts.count == 2 { Text(parts[0]).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Text(engine).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(Color.secondary.opacity(0.15)))
                Spacer(minLength: 8)
                action().controlSize(.small)
            }
            ProgressView(value: fraction)
            Text(status).font(.caption).monospacedDigit().foregroundStyle(failed ? .orange : .secondary).lineLimit(2)
        }
    }

    private func status(_ job: Downloads.Job) -> String {
        switch job.state {
        case .preparing: return "Preparing…"
        case .pausing: return "Pausing…"
        case .paused: return "Paused · resumes where it stopped"
        case .failed(let why): return why.isEmpty ? "Failed" : why
        case .finished: return "Downloaded"
        case .running:
            let done = String(format: "%.1f", Double(job.done) / 1e9), total = String(format: "%.1f GB", Double(job.expected) / 1e9)
            let progress = job.expected > 0 ? String(format: "%.0f%% · %@ of %@", job.fraction * 100, done, total) : "\(done) GB"
            return [progress, job.timeLeft].compactMap { $0 }.joined(separator: " · ")
        }
    }

    @ViewBuilder private func action(_ job: Downloads.Job) -> some View {
        switch job.state {
        case .preparing, .running:
            Button("Pause") {
                kapitsa.pause(job.id)
                if let drafter = kapitsa.attachedDrafter(of: job.id) { kapitsa.pause(drafter) }
            }
        case .pausing:
            Button("Pausing…") {}.disabled(true)
        case .paused:
            Button("Resume") { kapitsa.start(job.id, title: job.title, expectedBytes: job.expected) }
        case .failed:
            Button("Retry") { kapitsa.start(job.id, title: job.title, expectedBytes: job.expected) }
        case .finished:
            EmptyView()
        }
    }
}

private extension Downloads.State {
    var isFailure: Bool { if case .failed = self { return true }; return false }
}

/// Splash's updates on Home: one installing, one just installed, or a newer Splash waiting (with Update), from
/// `SplashUpdater`'s launch and daily checks. Nothing when Splash isn't installed or is up to date.
private struct SplashUpdateCard: View {
    @ObservedObject var updater = SplashUpdater.shared
    @AppStorage("keepSplashUpdated") private var keepUpdated = true

    var body: some View {
        if updater.updating {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Updating Splash to \(updater.available?.version ?? "the latest version")").font(.headline)
                    Text(updater.step).font(.callout).foregroundStyle(.secondary)
                }
            }.card()
        } else if let result = updater.result, !updater.failed {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Splash \(result.prefix(1).lowercased() + result.dropFirst())").font(.headline)
                    Text(updater.automatic ? "Installed by itself while Splash was idle. Splash models use it from their next load."
                                           : "Splash models use it from their next load.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { updater.clearResult() }
            }.card()
        } else if let release = updater.offered {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: updater.failed ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(updater.failed ? Color.orange : Color.accentColor).font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Splash \(release.version) is available").font(.headline)
                    Text(detail(release)).font(.callout).foregroundStyle(updater.failed ? Color.orange : Color.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if !release.notes.isEmpty {
                        Text(release.notes.prefix(2).map { "•  " + $0 }.joined(separator: "\n"))
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Link("Release Notes", destination: release.page).font(.callout)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    Button(updater.failed ? "Try Again" : "Update") { updater.update() }
                        .buttonStyle(.borderedProminent).fixedSize()
                    Button("Not Now") { updater.dismiss() }.buttonStyle(.link)
                }
            }.card()
        }
    }

    private func detail(_ release: SplashUpdate.Release) -> String {
        if updater.failed, let result = updater.result { return result }
        let current = updater.runtime.map { "You have \($0.version)." } ?? ""
        return keepUpdated ? "\(current) It installs by itself once no Splash model is loaded and the Splash app is closed, or update now."
                           : "\(current) Update installs it; unload a Splash model first."
    }
}

private struct ServerCard: View {
    @ObservedObject var store: AppStore
    @ObservedObject var server: ServerController
    @ObservedObject private var splash = SplashUpdater.shared
    /// Splash's Energy Mode (Prefs.splashEnergy), observed so a change in Settings shows here.
    @AppStorage("splashEnergy") private var energy = SplashEnergy.high.rawValue
    /// Said when the running Splash couldn't take a new Energy Mode at once.
    @State private var energyNote: String?
    /// Bumped when a LoRA adapter is picked here.
    @State private var loraPicks = 0
    @AppStorage("fastProfile") private var fastProfile = false
    /// The model Load starts (Prefs.lastModel), observed so choosing one here updates the card.
    @AppStorage("lastModelPath") private var nextPath = ""
    /// Bumped when a context is picked here, so the card reads the new choice.
    @State private var contextPicks = 0
    /// Bumped when a thinking level is picked here, likewise.
    @State private var thinkingPicks = 0
    /// Bumped when a loop adapter is picked here, likewise.
    @State private var loopPicks = 0
    /// Loop is an experimental feature: its menu shows only with Settings › Show Experimental Features on.
    @AppStorage(Page.experimentalKey) private var experimental = false

    var suggestion: LocalModel? {
        if let model = store.model(at: nextPath) { return model }
        return store.agentModel
    }

    /// The engine for the next load: switching picks the same model in the other engine when it has one.
    private var engineChoice: Binding<Engine> {
        Binding(get: { suggestion?.engine ?? .kapitsa }, set: { engine in
            if let model = store.model(like: suggestion, for: engine) { Prefs.choose(model); nextPath = model.path }
        })
    }

    /// The context the next load uses, from the sizes the model offers, each with the memory it needs; remembered
    /// for that model.
    private func contextPicker(_ model: LocalModel) -> some View {
        let choice = Binding<String>(get: { _ = contextPicks; return Prefs.context(for: model) },
                                     set: { Prefs.choose(context: $0, for: model); contextPicks += 1 })
        return Menu {
            Picker("Context", selection: choice) {
                ForEach(model.contexts, id: \.self) { context in
                    let label = model.contextLabel(context)
                    if let tokens = model.contextTokens(context), let need = SystemMemory.estimatedNeedGB(model, tokens: tokens) {
                        Text(label + String(format: "  ·  about %.1f GB", need)
                             + (SystemMemory.spillsToSSD(model, tokens: tokens) ? ", rest on SSD" : "")).tag(context)
                    } else {
                        Text(label).tag(context)
                    }
                }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            ChipLabel(icon: "text.line.last.and.arrowtriangle.forward", title: "Context",
                      value: model.contextLabel(choice.wrappedValue).replacingOccurrences(of: " (Max)", with: ""))
        }
        .chipMenu()
        .help("The context the next load uses. Larger holds longer conversations and takes more memory.")
    }

    /// The thinking the agents' and other apps' requests get with this model, for a model whose thinking can be set:
    /// Nearloop sets it on each request as it passes, so a change applies to the next request, loaded or not.
    @ViewBuilder private func thinkingPicker(_ model: LocalModel) -> some View {
        if let options = Thinking.options(for: model) {
            let choice = Binding<String>(get: {
                _ = thinkingPicks
                let level = Prefs.thinking(for: model)
                return Thinking.choices(options).contains(level) ? level : Thinking.auto
            }, set: { Prefs.setThinking($0, for: model); thinkingPicks += 1 })
            Menu {
                Picker("Thinking", selection: choice) {
                    ForEach(Thinking.choices(options), id: \.self) { Text(Thinking.label($0, options).replacingOccurrences(of: "Agent Thinking: ", with: "")).tag($0) }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                ChipLabel(icon: "brain", title: "Agent Thinking",
                          value: Thinking.label(choice.wrappedValue, options).replacingOccurrences(of: "Agent Thinking: ", with: ""))
            }
            .chipMenu()
            .help("How much the model thinks before answering for coding agents and other apps, including apps with no setting of their own. App Decides leaves it to each app. Nearloop’s Chat has its own Think menu. Takes effect on the next request; no reload.")
        }
    }

    /// The loop adapter the next load uses, for a model whose engine says it can run one (`LocalModel.loops`): Off,
    /// an adapter chosen before, or another folder. Remembered for that model; takes effect at the next load.
    @ViewBuilder private func loopPicker(_ model: LocalModel) -> some View {
        if model.loops && experimental {
            let _ = loopPicks
            let current = Prefs.loopAdapter(for: model)
            Menu {
                Button { Prefs.setLoopAdapter(nil, for: model); loopPicks += 1 } label: {
                    if current == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                }
                let recent = Prefs.recentLoopAdapters.compactMap(LoopAdapter.read)
                if !recent.isEmpty {
                    Section("Adapters") {
                        ForEach(recent, id: \.folder) { adapter in
                            Button { Prefs.setLoopAdapter(adapter.folder, for: model); loopPicks += 1 } label: {
                                let title = adapter.name + "  ·  " + adapter.label
                                if adapter.folder == current?.folder { Label(title, systemImage: "checkmark") } else { Text(title) }
                            }
                        }
                    }
                }
                Divider()
                Button("Choose Adapter Folder…") { chooseLoopAdapter(for: model) }
                if let search = LoopAdapter.searchURL(family: model.architecture) {
                    Button("Find Adapters on Hugging Face") { NSWorkspace.shared.open(search) }
                }
            } label: {
                ChipLabel(icon: "repeat", title: "Loop", value: current?.label ?? "Off")
            }
            .chipMenu()
            .help("A loop adapter runs the model's middle layers two or three times a token: it can answer hard problems better, writes more slowly and holds more memory per token of context. Choose the folder holding its \(LoopAdapter.manifest) and .safetensors. Takes effect at the next load.")
        }
    }

    private func chooseLoopAdapter(for model: LocalModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the folder holding the loop adapter (\(LoopAdapter.manifest) and its .safetensors)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard LoopAdapter.read(url.path) != nil else {
            let alert = NSAlert()
            alert.messageText = "That folder holds no loop adapter"
            alert.informativeText = "A loop adapter's folder holds \(LoopAdapter.manifest) and loop_adapter_mlx.safetensors, as its Hugging Face repository has them."
            alert.runModal()
            return
        }
        Prefs.setLoopAdapter(url.path, for: model)
        loopPicks += 1
    }

    /// Splash's Energy Mode, for a Splash model loaded or about to load, when this Splash takes it. A running model
    /// changes at once; one Splash can't change while running takes it at its next load.
    @ViewBuilder private func energyPicker(running: Bool) -> some View {
        if splash.options.contains("--gpu-share") {
            let current = SplashEnergy(rawValue: energy) ?? .high
            Menu {
                ForEach(SplashEnergy.allCases, id: \.self) { mode in
                    Button { choose(mode, running: running) } label: {
                        if mode == current { Label(mode.title, systemImage: "checkmark") } else { Text(mode.title) }
                    }
                }
            } label: {
                ChipLabel(icon: current == .high ? "bolt" : "leaf", title: "Energy",
                          value: current.title + (energyNote.map { " (\($0))" } ?? ""))
            }
            .chipMenu()
            .help("Splash’s Energy Mode: the share of the GPU’s time Splash keeps busy. High Performance runs at full speed; Balanced at about three quarters, with less power and quieter fans; Power Saver at about half, with the least. Changes a loaded model at once, and applies to every Splash model.")
        }
    }

    private func choose(_ mode: SplashEnergy, running: Bool) {
        energy = mode.rawValue
        energyNote = nil
        Task { if await !SplashEnergy.choose(mode) { energyNote = "at next load" } }
    }

    /// The LoRA adapter a Splash model loads with, when this Splash takes one (Experimental): Off, one chosen
    /// before, or another folder. Remembered for that model; takes effect at the next load.
    @ViewBuilder private func loraPicker(_ model: LocalModel) -> some View {
        if model.engine == .splash, experimental, splash.options.contains("--lora") {
            let _ = loraPicks
            let current = Prefs.lora(for: model)
            Menu {
                Button { Prefs.setLora(nil, for: model); loraPicks += 1 } label: {
                    if current == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                }
                let recent = Prefs.recentLoras.compactMap(LoraAdapter.read)
                if !recent.isEmpty {
                    Section("Adapters") {
                        ForEach(recent, id: \.folder) { adapter in
                            Button { Prefs.setLora(adapter.folder, for: model); loraPicks += 1 } label: {
                                let title = adapter.name + (adapter.base.map { "  ·  for " + $0 } ?? "")
                                if adapter.folder == current?.folder { Label(title, systemImage: "checkmark") } else { Text(title) }
                            }
                        }
                    }
                }
                Divider()
                Button("Choose Adapter Folder…") { chooseLora(for: model) }
                if let search = LoraAdapter.searchURL(for: model) {
                    Button("Find LoRAs on Hugging Face") { NSWorkspace.shared.open(search) }
                }
            } label: {
                ChipLabel(icon: "paintbrush.pointed", title: "LoRA", value: current?.name ?? "Off")
            }
            .chipMenu()
            .help("A LoRA adapter changes how the model writes, such as a style or a task it was trained for, without changing its weights. Use one trained for this model. Choose the folder holding \(LoraAdapter.config) and \(LoraAdapter.weights). Takes effect at the next load.")
        }
    }

    private func chooseLora(for model: LocalModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the folder holding the LoRA adapter (\(LoraAdapter.config) and \(LoraAdapter.weights))."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard LoraAdapter.read(url.path) != nil else {
            let alert = NSAlert()
            alert.messageText = "That folder holds no LoRA adapter"
            alert.informativeText = "A LoRA adapter’s folder holds \(LoraAdapter.config) and \(LoraAdapter.weights), as its Hugging Face repository has them."
            alert.runModal()
            return
        }
        Prefs.setLora(url.path, for: model)
        loraPicks += 1
    }

    /// Every model ready to load, by engine, to pick the next one without leaving Home.
    private var modelMenu: some View {
        Menu {
            ForEach(store.engines, id: \.self) { engine in
                Section(engine.name) {
                    ForEach(store.runnable.filter { $0.engine == engine }) { model in
                        Button { Prefs.choose(model); nextPath = model.path } label: {
                            if model.path == suggestion?.path { Label(model.name, systemImage: "checkmark") } else { Text(model.name) }
                        }
                    }
                }
            }
            Divider()
            Button("Open Library…") { store.page = .models }
            Button("Download Models…") { store.page = .discover }
        } label: {
            ChipLabel(icon: "square.stack.3d.up", title: nil, value: "Change Model")
        }
        .chipMenu()
        .help("Pick the model Load starts, with \(Engines.list(store.engines.map(\.name), joiner: "or"))")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        StatusDot(server: server)
                        Text(status).font(.caption.weight(.semibold)).foregroundStyle(statusTint).textCase(.uppercase)
                    }
                    Text(headline).font(.system(size: 24, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        .help(headlineHelp)
                    subtitle.font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    if server.phase == .ready, server.stats.weightsReleased {
                        Label("Memory freed while idle. The next request reads the model back.", systemImage: "moon.zzz")
                            .font(.caption).foregroundStyle(.secondary)
                            .help("Splash frees the model’s memory after a while without requests (Settings › Engine › Free Memory When Idle).")
                    }
                }
                // The name and status keep room to be read, however wide the action beside them.
                .frame(minWidth: 240, alignment: .leading).layoutPriority(1)
                Spacer(minLength: 12)
                primaryAction
            }
            let chips = chipRow
            if hasChips {
                Divider().opacity(0.6)
                chips
            }
            if server.owned {
                Divider()
                LiveStats(server: server)
                promptCacheNote
            } else if server.phase == .external, Offload.shared.serving {
                Divider()
                OffloadLiveStats()
            }
        }.card(padding: 24)
    }

    /// What the card is doing, above the model's name.
    private var status: String {
        switch server.phase {
        case .ready: return "Running"
        case .starting: return server.restarting != nil ? "Restarting" : "Loading"
        case .stopping: return server.record?.persistentCache == true ? "Saving Cache" : "Stopping"
        case .external: return Offload.shared.owns(port: server.externalPort) ? "Running with iPhone" : "External Server"
        case .failed: return "Failed to Start"
        case .stopped:
            if let model = suggestion, model.drive == nil { return "Ready to Load" }
            return "No Model Loaded"
        }
    }

    private var statusTint: Color {
        switch server.phase {
        case .ready, .external: return .green
        case .starting, .stopping: return .orange
        case .failed: return .red
        case .stopped: return .secondary
        }
    }

    /// The model, in large type: the one running, or the one Load starts.
    private var headline: String {
        switch server.phase {
        case .ready, .starting, .stopping:
            return server.restarting ?? server.record.map { Self.displayName($0.modelName).name } ?? "Model"
        case .external:
            return Offload.shared.owns(port: server.externalPort) ? Offload.shared.saved.modelName : "Another app’s server"
        case .failed, .stopped:
            return suggestion.map { Self.displayName($0.name).name } ?? "No Model Loaded"
        }
    }

    private var headlineHelp: String {
        if let record = server.record { return record.modelName }
        return suggestion?.name ?? ""
    }

    /// A model's name for the headline, and the build it names apart: "Qwen4-35B-A3B-Heretic-GGUF:IQ4_XS" reads
    /// "Qwen4-35B-A3B-Heretic" and "IQ4_XS"; "owner--Model" reads "Model". Nothing is listed by model.
    static func displayName(_ name: String) -> (name: String, build: String?) {
        var base = name, build: String?
        if let colon = name.lastIndex(of: ":") {
            base = String(name[..<colon])
            build = String(name[name.index(after: colon)...])
        }
        if let owner = base.range(of: "--", options: .backwards) { base = String(base[owner.upperBound...]) }
        for suffix in ["-GGUF", "-gguf"] where base.hasSuffix(suffix) { base.removeLast(suffix.count) }
        return (base.isEmpty ? name : base, build?.isEmpty == true ? nil : build)
    }

    /// Load before anything runs; Stop while it does.
    @ViewBuilder private var primaryAction: some View {
        if server.owned {
            Button(role: .destructive) { server.stop() } label: { Label("Stop", systemImage: "stop.fill").padding(.horizontal, 6) }
                .controlSize(.large).disabled(server.phase == .stopping)
        } else if server.phase == .external, Offload.shared.serving {
            Button(role: .destructive) { Offload.shared.stop() } label: { Label("Stop", systemImage: "stop.fill").padding(.horizontal, 6) }
                .controlSize(.large)
        } else if server.canLoad, let model = suggestion {
            Button { store.load(model, context: Prefs.context(for: model)) } label: {
                Label("Load", systemImage: "play.fill").font(.body.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.return, modifiers: .command)
            .disabled(model.drive != nil)
            .help(model.drive.map { $0.summary + " " + $0.advice } ?? "Load \(model.name) with \(model.engine.name) (⌘↩)")
        } else if server.canLoad {
            Button { store.page = store.runnable.isEmpty ? .discover : .models } label: {
                Label(store.runnable.isEmpty ? "Get a Model" : "Choose Model", systemImage: "square.stack.3d.up").padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
        }
    }

    /// Whether the chip row has anything to show.
    private var hasChips: Bool { server.owned || (server.canLoad && (suggestion != nil || store.engines.count > 1)) }

    /// Kapitsa's SSD prompt cache keeps agents' prompts across model loads; say when it can't.
    @ViewBuilder private var promptCacheNote: some View {
        let stats = server.stats
        if stats.promptCacheNoRoom || (stats.promptCacheLimit?.hasPrefix("0 ") == true && Prefs.diskCache == "auto") {
            Label("The prompt cache on the SSD is off: the disk has less than 10 GB free. After each model load, agents re-read their whole prompt (several seconds). Free up space, or move Storage to a bigger drive in Settings.",
                  systemImage: "externaldrive.badge.exclamationmark")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if Prefs.diskCache == "0" {
            Label("The prompt cache on the SSD is off (Settings › Storage), so agents re-read their prompt after each model load.", systemImage: "externaldrive")
                .font(.caption).foregroundStyle(.secondary)
        } else if let limit = stats.promptCacheLimit {
            Label("Prompt cache on the SSD: up to \(limit.replacingOccurrences(of: "iB", with: "B"))" +
                  (stats.promptCacheRestored > 0 ? ", \(stats.promptCacheRestored) conversations restored, so agents pick up without re-reading." : ", so agents pick up without re-reading after a reload."),
                  systemImage: "externaldrive.badge.checkmark")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var subtitle: some View {
        if let record = server.record {
            Text(([(record.engine ?? .kapitsa).name, contextSummary(record), record.loop.map { "Looped, " + $0 }, record.lora.map { "LoRA " + $0 }, profileLabel(record),
                   record.shared == true ? (ServerController.networkHost ?? "Network") + ":\(String(record.port))" : "127.0.0.1:\(String(record.port))",
                   record.apiId]
                  .compactMap { $0 }).joined(separator: "  ·  "))
        } else if case .failed(let reason) = server.phase {
            Text(reason)
        } else if server.phase == .external {
            let holder = Offload.shared.owns(port: server.externalPort) ? "iPhone Offload (Experimental)" : server.externalHolder
            Text(([ "Port \(String(server.externalPort))", holder.isEmpty ? nil : holder ].compactMap { $0 }).joined(separator: "  ·  "))
        } else if let model = suggestion, let trouble = model.drive {
            Text("Its files are on \(trouble.name), which " + (trouble.disconnected ? "isn’t connected." : "can’t be read."))
                .foregroundStyle(.orange).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        } else if let model = suggestion {
            // Before anything loads: the build, the engine, the context and the memory Load will start it with.
            let context = Prefs.context(for: model)
            let _ = (loopPicks, contextPicks)
            let need = model.contextTokens(context).flatMap { SystemMemory.estimatedNeedGB(model, tokens: $0) }
            Text(([Self.displayName(model.name).build, model.engine.name, model.contextLabel(context).replacingOccurrences(of: " (Max)", with: "") + " context",
                   need.map { String(format: "about %.1f GB", $0) }, Prefs.loopAdapter(for: model).map { "Looped, " + $0.label }]
                  .compactMap { $0 }.joined(separator: "  ·  ")) + speedNote(model))
                // Wraps rather than cutting off the engine and context in a narrow window.
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Load a model to start the local API server.")
        }
    }

    /// "128K context, 44.6K fits in memory" when Kapitsa's budget holds less than the context asked for.
    private func contextSummary(_ record: ServerRecord) -> String {
        let asked = "\(record.context.uppercased()) context"
        guard let usable = server.stats.usableContext, let full = server.stats.context, usable < full else { return asked }
        return asked + ", " + shortTokens(usable) + " fits in memory"
    }

    /// The profile this server runs with (nothing for a server started by an earlier build, which did not record
    /// it); a Mode changed since waits for the next load, so the card says so.
    private func profileLabel(_ record: ServerRecord) -> String? {
        guard let fast = record.fast else { return nil }
        let label = fast ? "Fast" : "Precise"
        return fast == fastProfile ? label : label + " (\(fastProfile ? "Fast" : "Precise") at next load)"
    }

    private func speedNote(_ model: LocalModel) -> String {
        guard let speed = store.benchmark(for: model)?.writing else { return "" }
        return String(format: "  ·  %.0f tok/s", speed)
    }

    /// The settings of the model running or about to load, as one row of quiet chips; wraps in a narrow window.
    @ViewBuilder private var chipRow: some View {
        FlowLayout(spacing: 8) {
            if server.owned {
                if let record = server.record, let model = store.model(at: record.modelPath) { thinkingPicker(model) }
                if server.record?.engine == .splash { energyPicker(running: true) }
                Button { store.showLog = true } label: { ChipLabel(icon: "doc.text.magnifyingglass", title: nil, value: "Logs", menu: false) }
                    .buttonStyle(.plain)
            } else if server.phase == .external, Offload.shared.serving {
                Button { store.page = .experimental } label: { ChipLabel(icon: "info.circle", title: nil, value: "Details", menu: false) }
                    .buttonStyle(.plain)
            }
            if server.canLoad {
                // The engine switch shows when more than one engine has a model to load.
                if store.engines.count > 1 {
                    Menu {
                        Picker("Engine", selection: engineChoice) {
                            ForEach(store.engines, id: \.self) { Text($0.name).tag($0) }
                        }
                        .pickerStyle(.inline).labelsHidden()
                    } label: {
                        ChipLabel(icon: "cpu", title: "Engine", value: engineChoice.wrappedValue.name)
                    }
                    .chipMenu()
                    .help("The engine the next load uses. Switching picks the same model in that engine when it has one.")
                }
                if !store.runnable.isEmpty { modelMenu }
                if let model = suggestion {
                    if !model.contexts.isEmpty { contextPicker(model) }
                    thinkingPicker(model)
                    loopPicker(model)
                    loraPicker(model)
                    if model.engine == .splash, !server.owned { energyPicker(running: false) }
                }
            }
        }
    }
}

/// A setting on Home's model card: an icon, what it is, and its value, in a soft capsule. A menu's shows a chevron.
private struct ChipLabel: View {
    let icon: String
    let title: String?
    let value: String
    var menu = true
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            if let title { Text(title).foregroundStyle(.secondary) }
            Text(value).foregroundStyle(.primary)
            if menu { Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary) }
        }
        .font(.callout).lineLimit(1).monospacedDigit()
        .padding(.horizontal, 11).padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(hovering ? 0.10 : 0.06)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([title, value].compactMap { $0 }.joined(separator: ": "))
    }
}

private extension View {
    /// A Menu drawn as its ChipLabel alone.
    func chipMenu() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

/// Home's live figures while iPhone Offload serves: oMLX's own counters and last request, and what the
/// phone did for the last long prompt.
private struct OffloadLiveStats: View {
    @ObservedObject var offload = Offload.shared

    var body: some View {
        let stats = offload.engineStats, status = offload.status, saved = offload.saved
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Circle().fill(busy ? Color.green : Color.secondary.opacity(0.5)).frame(width: 8, height: 8)
                Text(liveTitle).font(.headline)
                if status.activeTokens > 0 {
                    ProgressView(value: Double(status.activeProcessed), total: Double(max(1, status.activeTokens)))
                        .frame(width: 160).controlSize(.small)
                    Text("\(status.activeProcessed.formatted()) of \(status.activeTokens.formatted()) tokens")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 14) {
                Tile("Last Response", stats.last?.writing.map { String(format: "%.1f", $0) },
                     stats.last?.perStep.map { String(format: "tok/s writing · %.1f per draft step", $0) } ?? "tok/s writing")
                Tile("Prompt Reading", reading.map { String(format: "%.0f", $0) }, readingDetail)
                Tile("iPhone Layers", saved.tailLayers > 0 ? "\(saved.tailLayers) of \(saved.numLayers)" : nil, phoneTime ?? "run on the iPhone")
                Tile("Prompts with iPhone", status.completed.formatted(),
                     status.fallbacks > 0 ? "\(status.fallbacks) fell back to the Mac" : "over \(shortTokens(offload.minTokens)) tokens")
                Tile("Average Writing", stats.averageWriting.map { String(format: "%.1f", $0) }, "tok/s · \(stats.requests) requests")
                Tile("Tokens Written", stats.written > 0 ? stats.written.formatted() : nil, "this session")
                Tile("Mac Memory", stats.memoryUsed > 0 ? Offload.gigabytes(stats.memoryUsed) : nil,
                     stats.memoryMax > 0 ? "of \(Offload.gigabytes(stats.memoryMax)) oMLX may use" : "model loaded by oMLX")
                Tile("iPhone Memory", phoneFootprint.map(Offload.gigabytes), phoneBudget.map { "of \(Offload.gigabytes($0)) the app may use" } ?? "in use on the phone")
            }
            Text("Live figures come from oMLX and the iPhone’s Tail Worker. The Mac writes every reply; the iPhone helps read prompts over \(shortTokens(offload.minTokens)) tokens.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private var busy: Bool { offload.engineStats.active > 0 || offload.status.activeTokens > 0 }

    private var liveTitle: String {
        if offload.status.activeTokens > 0 { return "Reading Prompt with iPhone" }
        return offload.engineStats.active > 0 ? "Working" : "Idle"
    }

    /// The last long prompt the phone helped with when it is the newest prompt figure, else the log's.
    private var reading: Double? {
        offload.engineStats.last?.reading ?? (offload.status.lastRun?["tokens_per_second"] as? Double) ?? offload.engineStats.averageReading
    }

    private var readingDetail: String {
        if let run = offload.status.lastRun, let tokens = run["tokens"] as? Int, let speed = run["tokens_per_second"] as? Double {
            return String(format: "tok/s · with iPhone: %.0f on %@", speed, shortTokens(tokens))
        }
        return "tok/s · whole prompt"
    }

    private var phoneTime: String? {
        guard let run = offload.status.lastRun, let phone = run["phone_seconds"] as? Double, let mac = run["mac_seconds"] as? Double else { return nil }
        return String(format: "last prompt: iPhone %.0f s, Mac %.0f s", phone, mac)
    }

    private var phoneFootprint: Int64? {
        ((offload.status.lastRun?["device"] as? [String: Any])?["footprint"] as? NSNumber)?.int64Value
    }

    private var phoneBudget: Int64? { offload.phone.flatMap { offload.saved.budgets[$0.udid] } ?? offload.saved.budgets.values.first }
}

private struct GetStarted: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var splash = SplashTopPick.shared

    var body: some View {
        // A build of the recommended model on this Mac already (one that can't load now, as nothing here can) isn't
        // recommended again.
        let owned = RecommendedForMac.ownsRecommended(store: store, splash: splash)
        VStack(alignment: .leading, spacing: 16) {
            SectionHeader(title: "Get Started", detail: owned ? "Download a model or add an existing model folder." : "Download a recommended model or add an existing model folder.")
            RecommendedForMac(hidesOwned: true)
            if !owned, store.recommended == nil, let error = store.catalogError {
                Text(error).foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Button { store.page = .discover } label: { Label("Browse Catalog", systemImage: "sparkle.magnifyingglass") }
                Button { store.addLibrary() } label: { Label("Add Model Folder…", systemImage: "folder.badge.plus") }
            }.controlSize(.large)
        }
    }
}

/// In place of Get Started when the models are on a drive that isn't connected or can't be read: what is wrong and
/// what to do. Connecting the drive brings them back by itself (AppStore scans again when a drive mounts).
private struct ModelsOnDrive: View {
    @ObservedObject var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionHeader(title: "Your Models", detail: "They’re on a drive Nearloop can’t reach right now.")
            ForEach(store.driveTroubles, id: \.name) { trouble in
                HStack(alignment: .center, spacing: 18) {
                    Image(systemName: trouble.disconnected ? "externaldrive.badge.xmark" : "externaldrive.badge.exclamationmark")
                        .font(.title2).foregroundStyle(.orange)
                        .frame(width: 48, height: 48).background(Circle().fill(Color.orange.opacity(0.14)))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(trouble.summary).font(.title3.weight(.semibold))
                        Text("Your models are on this drive. " + trouble.advice)
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }.card(padding: 22)
            }
            HStack(spacing: 10) {
                Button { Task { await store.scan() } } label: { Label("Check Again", systemImage: "arrow.clockwise") }
                    .disabled(store.scanning)
                if store.driveTroubles.contains(where: { !$0.disconnected }),
                   let diskUtility = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.DiskUtility") {
                    Button { NSWorkspace.shared.openApplication(at: diskUtility, configuration: .init()) } label: {
                        Label("Open Disk Utility", systemImage: "stethoscope")
                    }
                }
                Button { store.page = .discover } label: { Label("Browse Catalog", systemImage: "sparkle.magnifyingglass") }
            }.controlSize(.large)
        }
    }
}

/// The catalog model suggested for this Mac, used on Home and Discover.
struct RecommendedCard: View {
    let family: CatalogFamily
    let variant: CatalogVariant
    @ObservedObject var downloads = Downloads.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            summary
            if let job = downloads.jobs[variant.id], job.showsProgress { DownloadProgressLine(job: job) }
        }.card(padding: 22)
    }

    private var summary: some View {
        HStack(alignment: .center, spacing: 18) {
            Image(systemName: "star.fill").font(.title2).foregroundStyle(.yellow)
                .frame(width: 48, height: 48).background(Circle().fill(Color.yellow.opacity(0.14)))
            VStack(alignment: .leading, spacing: 5) {
                Text("Recommended for Your Mac").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(family.title).font(.title3.weight(.semibold))
                    Text("\(variant.variant) · \(String(format: "%.1f GB", variant.gigabytes))").foregroundStyle(.secondary).monospacedDigit()
                }
                Text(family.about).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 16)
            VariantAction(variant: variant, prominent: true)
        }
    }
}

struct AgentLaunchTile: View {
    let agent: AgentInfo
    @ObservedObject var store: AppStore

    var body: some View {
        let installed = store.agents[agent.id] != nil
        // An agent the engine it would start on can't start: said on the tile, the whole reason on hover.
        let blocker = installed ? store.agentBlocker(agent.id) : nil
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                AgentIcon(agent: agent, active: installed)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.name).font(.headline).lineLimit(1)
                    if blocker != nil, let engine = store.agentEngine {
                        Text("Not with \(engine.name)").font(.caption).foregroundStyle(.orange).lineLimit(1)
                    } else {
                        Text(status(installed)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .help(blocker ?? "")
            if installed {
                HStack(spacing: 6) {
                    Button { store.launch(agent.id) } label: {
                        Label("Launch", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).disabled(store.launching != nil || blocker != nil).help(blocker ?? "")
                    let recent = Prefs.recentProjects
                    if !recent.isEmpty {
                        Menu {
                            ForEach(recent, id: \.self) { path in
                                Button(URL(fileURLWithPath: path).lastPathComponent) { store.launch(agent.id, project: URL(fileURLWithPath: path)) }
                            }
                        } label: { Image(systemName: "clock.arrow.circlepath") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Recent Projects").disabled(blocker != nil)
                    }
                }
            } else {
                Button { store.page = .agents } label: { Text("Set Up").frame(maxWidth: .infinity) }
            }
        }.card(padding: 16)
    }

    private func status(_ installed: Bool) -> String {
        guard installed else { return "Not installed" }
        let version = store.agentVersions[agent.id] ?? ""
        let number = version.split(separator: " ").first.map(String.init) ?? ""
        return number.isEmpty ? "Installed" : "v\(number)"
    }
}

private struct ConnectCard: View {
    @ObservedObject var server: ServerController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Connect Other Apps", systemImage: "link").font(.headline)
            CopyRow(label: "OpenAI URL", value: "http://127.0.0.1:\(server.port)/v1")
            CopyRow(label: "Anthropic URL", value: "http://127.0.0.1:\(server.port)")
            if let network = server.networkURL {
                CopyRow(label: "Network URL", value: network + "/v1")
            }
            CopyRow(label: "API Key", value: server.apiKey.isEmpty ? "local" : server.apiKey, secret: !server.apiKey.isEmpty)
            CopyRow(label: "Model ID", value: server.record?.apiId)
            Text("OpenAI and Anthropic compatible: Chat Completions, Responses and Messages. The model ID \(ServeSettings.anyModel) always means the model loaded, so an app set up with it needs no change when you load another\(server.networkURL == nil ? "" : "; other computers on your network use the Network URL").")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Today's tokens at a glance; the full history is on Usage.
private struct TodayCard: View {
    @ObservedObject var store: AppStore
    @ObservedObject var usage = UsageStore.shared

    var body: some View {
        let today = usage.usage(on: Date()) ?? DayUsage()
        VStack(alignment: .leading, spacing: 10) {
            Label("Today", systemImage: "chart.bar.xaxis").font(.headline)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(compactTokens(today.total)).font(.system(size: 28, weight: .bold)).monospacedDigit()
                Text("tokens").foregroundStyle(.secondary)
            }
            Text("\(today.requests) requests  ·  \(usage.currentStreak)-day streak").font(.caption).foregroundStyle(.secondary)
            Button("View Usage") { store.page = .usage }.buttonStyle(.link)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
