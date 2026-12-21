import SwiftUI

struct ModelsView: View {
    @ObservedObject var store = AppStore.shared
    @State private var query = ""
    @State private var showAll = false

    var visible: [LocalModel] {
        store.models.filter { (showAll || $0.available) && (query.isEmpty || ($0.name + $0.folder + $0.architecture).localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    TextField("Search", text: $query).textFieldStyle(.roundedBorder)
                    Picker("Show", selection: $showAll) {
                        Text("Compatible").tag(false)
                        Text("All Files").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                }.padding(12)
                List(selection: $store.selectedModelID) {
                    ForEach(store.listedLibraries, id: \.self) { library in
                        let rows = visible.filter { $0.library == library }
                        if !rows.isEmpty {
                            Section {
                                ForEach(rows) { ModelRow(model: $0, store: store).tag($0.id) }
                            } header: {
                                Text(store.libraryTitle(library)).help(library).contextMenu {
                                    Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: library)) }
                                    if library != store.downloadsPath && !store.isEngineLibrary(library) { Button("Remove from Library") { store.removeLibrary(library) } }
                                }
                            }
                        }
                    }
                    if visible.isEmpty {
                        // A scan can take a few seconds: until it's done, nothing found yet isn't "not here".
                        if store.scanning {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Looking for models…")
                            }.font(.caption).foregroundStyle(.secondary)
                        } else if !query.isEmpty, !store.models.isEmpty {
                            Text(showAll ? "No model matches “\(query)”." : "No compatible model matches “\(query)”. Select All Files to search every file.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(store.models.isEmpty ? "No models. Add a folder or download from Discover." : "No compatible models. Select All Files for details.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                Divider()
                HStack(spacing: 12) {
                    Button { store.addLibrary() } label: { Label("Add Folder", systemImage: "folder.badge.plus") }
                    Spacer()
                    if store.scanning { ProgressView().controlSize(.small) }
                    Button { Task { await store.scan() } } label: { Image(systemName: "arrow.clockwise") }.help("Rescan")
                }.buttonStyle(.borderless).padding(12)
            }
            // The list starts where the other pages' content does (their gutter), so switching to the Library does not
            // throw everything to the left; its own 12-point padding makes up the rest.
            .padding(.leading, Metrics.gutter - 12)
            .frame(minWidth: 260, idealWidth: 300 + Metrics.gutter - 12, maxWidth: 300 + Metrics.gutter - 12)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            // The detail is held to the room beside the list: a line that can't shrink is cut at the right there,
            // rather than widening the page past the window and cutting both its edges.
            GeometryReader { geometry in
                ScrollView {
                    if let model = store.selected {
                        ModelDetail(model: model, store: store, server: ServerController.shared)
                            .frame(maxWidth: 780, alignment: .leading)
                            .padding(.horizontal, 36).padding(.top, 30).padding(.bottom, 44)
                            .frame(maxWidth: .infinity)
                    } else {
                        ContentUnavailableView("No Model Selected", systemImage: "square.stack.3d.up", description: Text("Select a model, add a folder, or download from Discover."))
                            .padding(.top, 80)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }
        }
    }
}

private struct ModelRow: View {
    let model: LocalModel
    @ObservedObject var store: AppStore

    var tint: Color {
        switch model.status {
        case .verified: return .green
        case .candidate: return .accentColor
        case .importable: return .orange
        default: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(model.name).font(.system(size: 13, weight: .medium)).lineLimit(2)
                if store.server.record?.modelPath == model.path { Image(systemName: "bolt.fill").foregroundStyle(.green).font(.caption) }
            }
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 6, height: 6)
                Text(model.statusLabel).foregroundStyle(.secondary)
                if model.loadable { Text("· " + model.engine.name).foregroundStyle(model.engine.tint) }
                if let result = store.benchmark(for: model), let speed = result.writing {
                    Text(String(format: "· %.0f tok/s", speed)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(model.sizeLabel).monospacedDigit().foregroundStyle(.secondary)
            }.font(.caption)
        }.padding(.vertical, 3)
    }
}

private struct ModelDetail: View {
    let model: LocalModel
    @ObservedObject var store: AppStore
    @ObservedObject var server: ServerController
    @ObservedObject var bench = BenchmarkRunner.shared
    @State private var confirmDelete = false
    @State private var customContext = ""
    @State private var customProblem: String?

    var isLoaded: Bool { server.record?.modelPath == model.path }
    var relocating: Bool { store.relocations[model.path] != nil }
    var readme: URL { URL(fileURLWithPath: model.path).appendingPathComponent("README.md") }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.name).font(.system(size: 26, weight: .bold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Badge(text: model.statusLabel, color: model.verified ? .green : model.loadable ? .accentColor : .secondary,
                          symbol: model.verified ? "checkmark.seal.fill" : nil)
                    Badge(text: model.format + " · " + model.architecture)
                    if !model.drafter.isEmpty { Badge(text: "DFlash2", color: .purple, symbol: "bolt") }
                    if model.engine.driver.library != nil { Badge(text: "\(model.engine.name) Engine", color: model.engine.tint, symbol: "shippingbox") }
                    if model.loadable, model.format == "MLX" || model.engine.supports(.recordsVision) {
                        Badge(text: model.vision ? "Vision" : "Text only", color: model.vision ? .blue : .secondary, symbol: model.vision ? "eye" : "text.alignleft")
                            .help(model.vision ? "The folder keeps the model’s vision tower, so the chat can take images." : "A text-only conversion: the vision tower was left out.")
                    }
                    if isLoaded { Badge(text: "Loaded", color: .green, symbol: "bolt.fill") }
                }
                Text(model.reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let card = store.modelCard(for: model) {
                    Link("Model card ↗", destination: card).font(.callout).help(card.absoluteString)
                } else if FileManager.default.fileExists(atPath: readme.path) {
                    Button("Model card") { NSWorkspace.shared.open(readme) }
                        .buttonStyle(.link).font(.callout).help("Opens README.md in the model's folder")
                }
                if model.refused {
                    // Kapitsa's refusal is remembered until the folder or the engine changes; this forgets it, in case
                    // the failure was about something else after all, and the Load button comes back on the rescan.
                    Button("Try Again") {
                        ModelScanner.forgetRefusal(of: model.path)
                        Task { await store.scan() }
                    }.help("Forgets that Kapitsa refused this folder, so it can be loaded again")
                }
                if model.needsEngine {
                    Button("Choose Engine…") {
                        UserDefaults.standard.set(SettingsPage.Category.engine.rawValue, forKey: "settingsCategory")
                        store.page = .settings
                    }
                }
            }
            if model.loadable { loadCard; performanceCard }
            else if model.status == .importable { convertCard }
            infoCard
        }
        .sheet(item: $store.importTarget) { ImportSheet(model: $0) }
        .confirmationDialog("Move \(model.name) to the Trash?", isPresented: $confirmDelete) {
            Button("Move to Trash", role: .destructive) { store.trash(model) }
        } message: { Text(model.library == store.downloadsPath ? "You can restore it from the Trash or download it again from Discover." : "You can restore it from the Trash.") }
    }

    private var loadCard: some View {
        let tokens = model.contextTokens(store.context)
        let need = tokens.flatMap { SystemMemory.estimatedNeedGB(model, tokens: $0) } ?? SystemMemory.estimatedNeedGB(model)
        let fit = SystemMemory.fit(model, needGB: need)
        let warns = fit == .tight || (fit == .reclaims && Prefs.protectMemory)
        return VStack(alignment: .leading, spacing: 14) {
            // The action sits beside the title and the context control on its own row, so neither is
            // squeezed at narrow window widths.
            HStack {
                Text("Run").font(.headline)
                Spacer()
                if isLoaded {
                    Button("Stop", role: .destructive) { server.stop() }.controlSize(.large)
                } else {
                    Button { store.load(model) } label: { Label("Load with \(model.engine.name)", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(!server.canLoad || relocating || bench.running != nil)
                        .help(bench.running != nil ? "A benchmark is running" : "")
                }
            }
            // The picker keeps its segments at their size, so a model with many sizes (256K, 1M, a custom one)
            // makes a row wider than the page in a narrow window: the Custom box, then the picker, go under
            // the label, and the picker last shares the width out among its segments, so the page never
            // grows past the window.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    Text("Context").foregroundStyle(.secondary)
                    contextPicker(fitted: true)
                    customContextField
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        Text("Context").foregroundStyle(.secondary)
                        contextPicker(fitted: true)
                    }
                    customContextField
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text("Context").foregroundStyle(.secondary)
                    contextPicker(fitted: false)
                    customContextField
                }
            }
            if let customProblem {
                Label(customProblem, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A small context suits a short chat, not an agent: Claude Code alone sends about 20K tokens before
            // anything is typed. Suggest the size agents need when the model has it and it fits in memory.
            if let selected = model.contextTokens(store.context), selected < 65_536 {
                let suggestion = model.contexts.contains("128k") ? "128k" : model.contexts.contains("64k") ? "64k" : nil
                let fits = suggestion.flatMap { model.contextTokens($0) }.flatMap { tokens in
                    SystemMemory.estimatedNeedGB(model, tokens: tokens).map { SystemMemory.fit(model, needGB: $0) != .tight } } ?? true
                if let suggestion, fits {
                    HStack(spacing: 8) {
                        Label("Coding agents need 64K or more, and Claude Code works best at 128K; on \(model.contextLabel(store.context)) their replies get cut off within a few steps.",
                              systemImage: "lightbulb").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("Use \(model.contextLabel(suggestion).replacingOccurrences(of: " (Max)", with: ""))") { store.context = suggestion }
                            .controlSize(.small).disabled(!server.canLoad)
                    }
                }
            }
            Label(String(format: "Estimated memory%@: %.1f GB of %.0f GB",
                         tokens != nil && SystemMemory.kvBytesPerToken(model) != nil ? " at " + model.contextLabel(store.context).replacingOccurrences(of: " (Max)", with: "") : "",
                         need, SystemMemory.totalGB) + {
                switch fit {
                case .comfortable: return ""
                case .reclaims: return Prefs.protectMemory ? "  ·  More than is free now: close apps, or turn off Memory Protection in Settings"
                                                           : "  ·  macOS will compress idle app memory to make room"
                case .tight: return "  ·  May not fit on this Mac"
                }
            }() + (tokens.map { SystemMemory.spillsToSSD(model, tokens: $0) } == true
                   ? "  ·  \(model.engine.name) keeps the rest of a long conversation on the SSD" : ""),
                  systemImage: warns ? "exclamationmark.triangle" : "memorychip")
                .font(.caption).foregroundStyle(warns ? .orange : .secondary)
            contextEstimates
            if isLoaded, let usable = server.stats.usableContext {
                let limited = usable < (server.stats.context ?? usable)
                Label("Usable context: \(usable.formatted()) tokens" +
                      (server.stats.kvPerTokenKB.map { " (\($0) KB of memory per token)" } ?? "") +
                      (limited ? ". The memory budget limits it below the context chosen; close other apps or relax memory protection in Settings for more." : "."),
                      systemImage: limited ? "info.circle" : "checkmark.circle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !server.canLoad && !isLoaded {
                Text("Another model is running. Stop it to load this one.").font(.caption).foregroundStyle(.secondary)
            } else if server.phase == .external {
                Text("\(server.externalHolder.isEmpty ? "Another app" : server.externalHolder) is using port \(String(server.externalPort)). Loading this model offers a free port instead.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if isLoaded && server.phase == .ready && !model.verified {
                Button("Verify Model") { Task { await store.verify(model) } }
            }
        }.card()
    }

    /// The sizes as segments: at their own width when fitted, else sharing the width offered.
    private func contextPicker(fitted: Bool) -> some View {
        Picker("Context", selection: $store.context) {
            ForEach(model.contextOptions(including: store.context), id: \.self) { Text(model.contextLabel($0).replacingOccurrences(of: " (Max)", with: "")).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize(horizontal: fitted, vertical: true).disabled(!server.canLoad)
        .help("Tokens per conversation. Larger contexts use more memory.")
    }

    private var customContextField: some View {
        TextField("Custom", text: $customContext)
            .textFieldStyle(.roundedBorder).frame(width: 90).disabled(!server.canLoad)
            .help(model.nativeContext != nil ? "Any context from \(shortTokens(LocalModel.smallestCustom)) to \(model.contextLabel("max").replacingOccurrences(of: " (Max)", with: "")): 200k, 204800 or 1m. Press Return to use it."
                  : "This model doesn’t state its context limit, so only the sizes shown can be used.")
            .onSubmit { useCustomContext() }
            .onChange(of: customContext) { _, _ in customProblem = nil }
    }

    private func useCustomContext() {
        guard !customContext.trimmingCharacters(in: .whitespaces).isEmpty else { customProblem = nil; return }
        guard let limit = model.nativeContext else {
            customProblem = "\(model.name) doesn’t state its context limit, so only the sizes shown can be used."
            return
        }
        let largest = model.contextLabel("max").replacingOccurrences(of: " (Max)", with: "")
        guard let tokens = LocalModel.parseCustomContext(customContext) else {
            customProblem = "Enter a size such as 200k, 204800 or 1m."
            return
        }
        guard let context = model.customContext(tokens) else {
            customProblem = tokens > limit ? "\(model.name) handles at most \(largest) (\(limit.formatted()) tokens)."
                                           : "Use at least \(shortTokens(LocalModel.smallestCustom)) tokens."
            return
        }
        store.context = context
        customContext = ""
        customProblem = nil
    }

    @ViewBuilder private var fileButtons: some View {
        Button("Show in Finder") {
            // The model's own files, where an engine keeps them apart from its entry.
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.filesRoot.isEmpty ? model.path : model.filesRoot)])
        }
        if model.engine.supports(.manageFiles) { moveButtons }
        if model.engine == .splash { splashMoveMenu }
    }

    /// Where a Splash model's files can go: Splash's default cache, the folder in Settings › Storage, or any other.
    @ViewBuilder private var splashMoveMenu: some View {
        let busy = SplashMover.shared.blocker(model.engineModel) ?? (store.relocations[model.path] != nil ? "This model is being moved." : nil)
        let here = URL(fileURLWithPath: model.filesRoot).resolvingSymlinksInPath().standardizedFileURL.path
        let places = [SplashStorage.standard] + (SplashStorage.custom.map { [$0] } ?? [])
        Menu("Move To") {
            ForEach(places.map { $0.resolvingSymlinksInPath() }.reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }, id: \.path) { place in
                Button {
                    store.relocate(model, to: place)
                } label: {
                    Text(SplashMover.short(place) + (place == SplashStorage.standard.resolvingSymlinksInPath() ? " (Splash’s default)" : " (Settings › Storage)"))
                }
                .disabled(place.standardizedFileURL.path == here || !FileManager.default.fileExists(atPath: place.deletingLastPathComponent().path))
            }
            Divider()
            Button("Other Folder…") { store.relocate(model) }
        }
        .fixedSize()
        .disabled(busy != nil)
        .help(busy ?? "Move this model’s files to another folder or drive; Splash reads them from there")
    }

    @ViewBuilder private var moveButtons: some View {
        let busy = store.busyReason(model)
        Button("Move To…") { store.relocate(model) }
            .disabled(busy != nil)
            .help(busy ?? "Move this model to another folder or drive; it stays in your library")
        Button("Move to Trash…", role: .destructive) { confirmDelete = true }
            .disabled(busy != nil).help(busy ?? "")
    }

    /// The estimate for every context option, so the cost of a larger one is visible before loading.
    @ViewBuilder private var contextEstimates: some View {
        if let managed = SystemMemory.managedNeed(model) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 14, alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(model.contextOptions(including: store.context), id: \.self) { context in
                    if let tokens = model.contextTokens(context), let need = SystemMemory.estimatedNeedGB(model, tokens: tokens) {
                        let fit = SystemMemory.fit(model, needGB: need)
                        Text(model.contextLabel(context).replacingOccurrences(of: " (Max)", with: "") + String(format: "  %.1f GB", need)
                             + (SystemMemory.spillsToSSD(model, tokens: tokens) ? " + SSD" : ""))
                            .font(.caption.monospacedDigit()).lineLimit(1)
                            .foregroundStyle(fit == .tight ? Color.red : fit == .reclaims && Prefs.protectMemory ? Color.orange : Color.secondary)
                            .fontWeight(context == store.context ? .semibold : .regular)
                    }
                }
            }
            Text(String(format: "%@ reads from the SSD the weights it can stream. A conversation then grows in memory, up to about %.0f GB on this Mac; past that (+ SSD), %@ keeps the rest of it on the SSD, which is slower but still loads. ", model.engine.name, SystemMemory.managedBudgetGB, model.engine.name) +
                 {
                     switch managed.source {
                     case .measured: return "Measured when this model last loaded."
                     case let .sibling(name): return "Judged from \(name), another build of this model measured on this Mac, until this one loads."
                     case let .listed(mac): return "\(model.engine.name)’s list is for Macs with \(mac) GB or more; measured once it loads."
                     }
                 }())
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        } else if let kv = SystemMemory.kvBytesPerToken(model) {
            VStack(alignment: .leading, spacing: 6) {
                // A grid that wraps: six fixed figures in one row made the page wider than a narrow window, which
                // grew the window whenever the sidebar came back.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14, alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(model.contextOptions(including: store.context), id: \.self) { context in
                        if let tokens = model.contextTokens(context), let need = SystemMemory.estimatedNeedGB(model, tokens: tokens) {
                            let fit = SystemMemory.fit(model, needGB: need)
                            Text(model.contextLabel(context).replacingOccurrences(of: " (Max)", with: "") + String(format: "  %.1f GB", need))
                                .font(.caption.monospacedDigit()).lineLimit(1)
                                .foregroundStyle(fit == .tight ? Color.red : fit == .reclaims && Prefs.protectMemory ? Color.orange : Color.secondary)
                                .fontWeight(context == store.context ? .semibold : .regular)
                        }
                    }
                }
                let selected = model.contextTokens(store.context) ?? 0
                let fits = SystemMemory.tokensThatFit(model)
                Text("\(kv.bytes / 1024) KB of memory per token of context, " + (kv.measured ? "measured when this model last loaded." : "estimated from the model’s configuration until it loads.") +
                     (fits.map { $0 < selected ? " About \(shortTokens($0)) tokens fit in the memory free now; \(model.engine.name) limits the context to that." : "" } ?? ""))
                    .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var performanceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Performance").font(.headline)
                Spacer()
                if bench.running?.path == model.path {
                    ProgressView().controlSize(.small)
                    Button("View Progress") { store.page = .benchmarks }
                } else {
                    Button("Run Benchmark") { store.runBenchmark(model) }.disabled(bench.running != nil || !server.canLoad)
                        .help(!server.canLoad ? "Stop the running model to benchmark" : "Takes 3–8 minutes. Stops automatically if memory runs low.")
                }
            }
            if let result = store.benchmark(for: model) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                    Tile("Generation", result.writing.map { String(format: "%.1f", $0) }, "tok/s")
                    Tile("Prefill", result.reading.map { String(format: "%.0f", $0) }, "tok/s · 4K prompt")
                    Tile("Time to First Token", result.firstToken.map { String(format: "%.1f s", $0) }, "4K prompt")
                    Tile("Tool Calling", result.toolsPass ? "Pass" : "Fail", result.toolsPass ? "Agent-ready" : "Not agent-ready")
                }
                Text("Peak memory \(result.peakGB.map { String(format: "%.1f GB", $0) } ?? "—") · \(result.decoding)" +
                     (result.engine == Engine.kapitsa.name ? "" : " · Nearloop’s benchmark, over \(result.engine)’s API") +
                     (result.noGeneration.map { " · " + $0 } ?? "") +
                     (result.repetition ? " · Repetition detected" : "") + (result.contention ? " · GPU contention during run" : ""))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No benchmark yet. Measures generation speed, prefill speed, time to first token, tool calling and peak memory.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.card()
    }

    private var convertCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Convert to Kapitsa Format").font(.headline)
            Text("Creates a new model folder. The original file remains unchanged, and a preview validates the format first.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Convert…") { store.importTarget = model }.disabled(!server.canLoad)
        }.card()
    }

    private var infoCard: some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
            GridRow { Text("Size").foregroundStyle(.secondary); Text(model.sizeLabel).monospacedDigit() }
            if let native = model.nativeContext { GridRow { Text("Context Length").foregroundStyle(.secondary); Text("\(native.formatted()) tokens") } }
            if !model.drafter.isEmpty { GridRow { Text("Drafter").foregroundStyle(.secondary); Text(model.engineDraft.isEmpty ? URL(fileURLWithPath: model.drafter).lastPathComponent : model.engineDraft) } }
            if model.filesRoot.isEmpty {
                GridRow { Text("Location").foregroundStyle(.secondary); Text((model.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).lineLimit(3) }
            } else {
                // An engine that keeps its own entry for a model (Splash) reads the files from elsewhere: where they
                // are is what takes the space.
                GridRow { Text("Model Files").foregroundStyle(.secondary); Text((model.filesRoot as NSString).abbreviatingWithTildeInPath).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).lineLimit(3) }
                GridRow(alignment: .firstTextBaseline) {
                    Text("\(model.engine.name) Entry").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text((model.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).lineLimit(3)
                        Text("Links to the model files; it takes no space of its own.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            GridRow {
                Text("")
                VStack(alignment: .leading, spacing: 10) {
                    if let fraction = store.relocations[model.path] {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: fraction)
                            Text(String(format: "Moving…  %.0f%%", fraction * 100)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }.frame(maxWidth: 360)
                    }
                    HStack(spacing: 10) { fileButtons }
                }
            }
        }.font(.callout).card()
    }
}
