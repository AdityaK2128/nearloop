import AppKit
import ServiceManagement
import SwiftUI

/// Settings, as a page of the main window: categories on the left, the chosen one's form on the right.
struct SettingsPage: View {
    enum Category: String, CaseIterable, Identifiable {
        case general, shortcut, dictation, chat, images, server, engine, memory, storage, about
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "General"
            case .shortcut: return "Quick Chat"
            case .dictation: return "Dictation"
            case .chat: return "Web Search"
            case .images: return "Images"
            case .server: return "Server"
            case .engine: return "Engine"
            case .memory: return "Memory"
            case .storage: return "Storage"
            case .about: return "About"
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .shortcut: return "command"
            case .dictation: return "mic"
            case .chat: return "globe"
            case .images: return "eye"
            case .server: return "server.rack"
            case .engine: return "cpu"
            case .memory: return "memorychip"
            case .storage: return "externaldrive"
            case .about: return "info.circle"
            }
        }
    }

    @AppStorage("settingsCategory") private var category = Category.general.rawValue

    var body: some View {
        // One title and a row of tabs, like Discover: the app's sidebar is the only sidebar.
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Settings").font(.system(size: 28, weight: .bold))
                // Every tab stays in sight: the row wraps onto a second line when the window is too narrow.
                FlowLayout(spacing: 6) {
                        ForEach(Category.allCases) { item in
                            let selected = category == item.rawValue
                            Button { category = item.rawValue } label: {
                                Label(item.title, systemImage: item.symbol)
                                    .font(.callout.weight(selected ? .semibold : .regular))
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(Capsule().fill(selected ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.05)))
                                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                                    .contentShape(Capsule())
                            }.buttonStyle(.plain)
                        }
                }
                // The row stops redrawing after the first change of tab (macOS 27), so the highlight stayed
                // on one tab while the pages changed; a row per tab is drawn fresh.
                .id(category)
            }
            // Lined up with the forms' rows, which sit 20 points inside their own width.
            .padding(.horizontal, 20)
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.top, 28).padding(.bottom, 4)
            .frame(maxWidth: .infinity)
            Group {
                switch Category(rawValue: category) ?? .general {
                case .general: GeneralSettings()
                case .shortcut: QuickChatSettings()
                case .dictation: DictationSettings()
                case .chat: ChatSettings()
                case .images: ImagesSettings()
                case .server: ServerSettings()
                case .engine: EngineSettings()
                case .memory: MemorySettings()
                case .storage: StorageSettings()
                case .about: AboutSettings()
                }
            }
            // The forms blend into the page instead of drawing their own background under the title bar.
            .scrollContentBackground(.hidden)
            .modifier(NoTopScrollEdge())
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

/// macOS 26 and later blur scrolled content under the title bar; on a settings form that reads as an empty bar.
private struct NoTopScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) { content.scrollEdgeEffectHidden(true, for: .top) } else { content }
    }
}

/// "Settings…" in the app menu (⌘,) and the menu bar: opens the Settings page in the main window.
struct OpenSettingsButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") {
            AppStore.shared.page = .settings
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }.keyboardShortcut(",", modifiers: .command)
    }
}

struct GeneralSettings: View {
    @AppStorage("terminalApp") private var terminal = "terminal"
    @AppStorage("autoStartLastModel") private var autoStart = false
    @AppStorage(Page.experimentalKey) private var experimental = false
    @AppStorage(Prefs.macMonitoringKey, store: Prefs.defaults) private var macMonitoring = true
    @State private var loginItem = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                Toggle("Open at Login", isOn: Binding(get: { loginItem }, set: { on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch { AppStore.shared.errorMessage = error.localizedDescription }
                    loginItem = SMAppService.mainApp.status == .enabled
                }))
                Toggle("Load Last Model at Launch", isOn: $autoStart)
            } footer: {
                Text("Nearloop keeps running in the menu bar when its window is closed, so the server and its keyboard shortcuts keep working.")
            }
            Section {
                Picker("Open Coding Agents In", selection: $terminal) {
                    Text("Terminal").tag("terminal")
                    Text(Agents.ghostty == nil ? "Ghostty (Not Installed)" : "Ghostty").tag("ghostty")
                }
            } footer: {
                Text("The terminal app a coding agent opens in when you launch it from Nearloop.")
            }
            Section {
                Toggle("Mac Monitoring", isOn: Binding(get: { macMonitoring }, set: { Prefs.setMacMonitoring($0) }))
            } footer: {
                Text("Shows this Mac’s CPU, GPU, memory, power, temperatures and fans on Home. Nearloop reads them only while Home can be seen. Off, it reads none of them, and macOS runs the fans.")
            }
            Section {
                Toggle("Show Experimental Features", isOn: Binding(get: { experimental }, set: { on in
                    experimental = on
                    if !on, AppStore.shared.page.section == "Experimental" { AppStore.shared.page = .settings }
                }))
            } footer: {
                Text("Adds an Experimental section to the sidebar with features that are still being tested, such as iPhone Offload and the Loop menu on Home for models that can run a loop adapter. They need extra setup and may change or be removed.")
            }
            UpdateSettings()
        }.formStyle(.grouped)
    }
}

struct ServerSettings: View {
    @AppStorage("port") private var port = 8000
    @AppStorage("slots") private var slots = 1
    @AppStorage("shareOnNetwork") private var share = false
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("loadOnRequest") private var loadOnRequest = true
    @AppStorage("restartEngine") private var restartEngine = true
    @AppStorage("repairToolCalls") private var repairToolCalls = true
    /// Bumped when Keep Awake is set, whose default follows Allow Network Access until then.
    @State private var awakeChanges = 0
    @ObservedObject private var server = ServerController.shared

    var body: some View {
        Form {
            Section {
                TextField("Port", value: $port, format: .number.grouping(.never))
                if server.phase == .external, server.externalPort == port, !server.externalHolder.isEmpty {
                    Text("\(server.externalHolder) is using port \(String(port)). Loading a model offers the next free port, for that time or from then on.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if let record = server.record, record.port != port {
                    Text("The loaded model runs on port \(String(record.port)); port \(String(port)) applies from the next load.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Allow Network Access", isOn: $share)
                SecureField("API Key", text: $apiKey, prompt: Text("Optional"))
                Text(share && apiKey.isEmpty ? "The server is reachable on your local network without authentication. Set an API key to require one."
                     : "Agents and Chat use the key automatically. Changes take effect at the next model load.")
                    .font(.caption).foregroundStyle(share && apiKey.isEmpty ? .orange : .secondary)
            } header: {
                Text("Connection")
            }
            Section {
                Picker("Concurrent Requests", selection: $slots) {
                    Text("Automatic (up to 4)").tag(0)
                    ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                }
                Text("Requests beyond this wait their turn. Each one in flight keeps its own conversation in memory, so more of them means less context each. Choose 2 or more to let two agents or apps work at the same time.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Load the Model an App Asks For", isOn: $loadOnRequest)
                Text("Apps see every model in the Library at /v1/models. A request naming another one loads it in place of the loaded model once the requests in progress finish, with the memory check and the context it last used. From another computer this needs the API key. The model ID \(ServeSettings.anyModel), or any name not in the Library, means the loaded model.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Repair Tool Calls", isOn: $repairToolCalls)
                Text("Small local models sometimes get a tool call slightly wrong: a missing bracket, a number in quotes, the tool’s name spelled differently, or the call written into the reply instead of made. Nearloop mends these on their way to the agent, against the tools it offered, so the agent doesn’t fail the call and retry. Usage shows how often each model needed it.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Requests")
            }
            Section {
                Toggle("Restart the Model If It Stops Unexpectedly", isOn: $restartEngine)
                Text("If the engine crashes, or stops responding for a while with nothing happening, Nearloop loads the same model again on the same port, with the memory check. Apps’ requests wait for it, and one the engine dropped before answering goes to the new one, so agents carry on. After \(RecoveryPolicy.limit) restarts in \(Int(RecoveryPolicy.window / 60)) minutes it stops trying.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Keep This Mac Awake While Serving", isOn: Binding(get: { _ = awakeChanges; return Prefs.keepAwake }, set: { on in
                    UserDefaults.standard.set(on, forKey: "keepAwake")
                    awakeChanges += 1
                    server.updateAwake()
                }))
                Text("While a model is loaded, the Mac doesn’t go to sleep when idle, so apps on other computers can reach it. The display still turns off. A MacBook with its lid closed sleeps unless it’s on power with a display connected.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Reliability")
            }
        }.formStyle(.grouped)
    }
}

struct MemorySettings: View {
    @AppStorage("protectMemory") private var protect = true
    @AppStorage("memoryMargin") private var margin = 2.0

    var body: some View {
        Form {
            Section {
                Toggle("Memory Protection", isOn: $protect)
                Slider(value: $margin, in: 1...8, step: 0.5) { Text("Reserved for Other Apps: \(margin, specifier: "%.1f") GB") }.disabled(!protect)
            } footer: {
                Text("Before a model loads, Nearloop checks that it fits beside what your other apps are using, keeping this reserve free, and holds the engine to that budget, so a model never drives macOS into heavy swapping. Models that don’t fit are declined with an explanation. Applies to Kapitsa and Splash alike.")
            }
            Section {
                LabeledContent("System Memory", value: String(format: "%.0f GB total · %.0f GB available", SystemMemory.totalGB, SystemMemory.availableGB()))
            }
        }.formStyle(.grouped)
    }
}

struct StorageSettings: View {
    var body: some View {
        Form {
            LabeledContent("Chats") {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([AppPaths.support.appendingPathComponent("Chats")])
                }
            }
            KapitsaStorageSection()
            if splashInstalled { SplashStorageSection() }
            CachesSection()
        }.formStyle(.grouped)
        .task { splashInstalled = await Task.detached { Splash.findRuntime() != nil }.value }
    }

    @State private var splashInstalled = false
}

/// Where Kapitsa keeps what it downloads and makes (its data location), and the folders of models it reads from.
private struct KapitsaStorageSection: View {
    @AppStorage("runtimeFolder") private var runtime = ""
    @ObservedObject private var store = AppStore.shared

    var body: some View {
        Section("Kapitsa") {
            LabeledContent("Data Location") {
                HStack {
                    Text(runtime.isEmpty ? "~/.cache/kapitsa (default)" : (runtime as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).help(Kapitsa.home.path)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK, let url = panel.url { change(to: url.path) }
                    }
                    if !runtime.isEmpty { Button("Reset") { change(to: "") } }
                }
            }
            Text("Where Kapitsa saves the models you download (in its models folder), the models it converts, its prompt cache, logs and temporary files. An external drive saves internal storage. Models already downloaded stay where they are, and stay in the Library.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LabeledContent("Model Folders") {
                Button("Add Folder…") { store.addLibrary(show: false) }
            }
            ForEach(store.libraries, id: \.self) { folder in
                HStack {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    Text((folder as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(folder)
                    Spacer()
                    Button { store.removeLibrary(folder) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove from the Library. The files stay.")
                }
            }
            Text("Folders of models you already have, such as on an external drive. Their MLX models and GGUF files are listed in the Library and load from where they are; removing a folder here leaves its files.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A new data location: what Kapitsa downloaded to the old one stays listed, where it is.
    private func change(to path: String) {
        let left = Kapitsa.downloads
        runtime = path
        store.keepListed(downloadsLeft: left)
        Task { await store.scan() }
    }
}

/// What builds up on disk and can go: sizes, the prompt cache's limit, and Clear Caches (`Caches`).
private struct CachesSection: View {
    @AppStorage("diskCache") private var diskCache = "auto"
    @ObservedObject private var server = ServerController.shared
    @State private var sizes: [Caches.Kind: Int64] = [:]
    @State private var measuring = true
    @State private var confirming = false
    @State private var note: String?

    var body: some View {
        Section {
            Picker("Prompt Cache Limit", selection: $diskCache) {
                Text("Automatic (up to 32 GB)").tag("auto")
                ForEach(["2G", "5G", "8G", "16G", "32G"], id: \.self) { Text("\($0.dropLast()) GB").tag($0) }
                Text("Off").tag("0")
            }
            ForEach(Caches.Kind.allCases.filter { ($0 != .offloadCache && $0 != .splashCache) || (sizes[$0] ?? 0) > 0 }) { kind in
                LabeledContent {
                    Text(measuring ? "…" : ByteCountFormatter.string(fromByteCount: sizes[kind] ?? 0, countStyle: .file))
                        .monospacedDigit().foregroundStyle(.secondary)
                } label: {
                    Text(kind.title)
                    Text(kind.detail)
                }
            }
            HStack {
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button("Clear Caches…") { confirming = true }.disabled(measuring || total == 0)
            }
        } header: {
            Text("Caches")
        } footer: {
            Text("Nothing here is needed later: chats, models and settings are kept elsewhere and never cleared. Nearloop trims these by itself at launch and at every model load: the prompt cache keeps within its limit by dropping the least recently used models’ caches first, logs over 20 MB keep their last 2 MB, and temporary files go after a day. A smaller limit means agents re-read long prompts more often after a reload.")
                .foregroundStyle(.secondary)
        }
        .task { await measure() }
        .onChange(of: diskCache) { Task { await tidy() } }
        .confirmationDialog("Clear \(ByteCountFormatter.string(fromByteCount: clearable, countStyle: .file)) of caches?", isPresented: $confirming) {
            Button("Clear Caches", role: .destructive) { Task { await clear() } }
        } message: {
            Text(server.running
                 ? "The loaded model’s prompt cache and the logs stay until it is unloaded. Agents then re-read their next long prompt once."
                 : "Agents re-read their next long prompt once. Chats and models aren’t touched.")
        }
    }

    private var total: Int64 { sizes.values.reduce(0, +) }
    private var clearable: Int64 {
        sizes.filter { !(server.running && $0.key.inUseWhileServing) }.values.reduce(0, +)
    }

    private func measure() async {
        measuring = true
        sizes = await Task.detached(priority: .utility) { Caches.sizes() }.value
        measuring = false
    }

    /// A new limit applies at once to the caches no model is using; the loaded model's engine keeps its own within it.
    private func tidy() async {
        let freed = await Task.detached(priority: .utility) { Caches.maintain() }.value
        note = freed > 0 ? "Freed \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))." : nil
        await measure()
    }

    private func clear() async {
        let serving = server.running
        let freed = await Task.detached(priority: .utility) { Caches.clear(Set(Caches.Kind.allCases), serving: serving) }.value
        note = "Freed \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))."
        await measure()
    }
}

/// Where Splash's downloads go, and moving the installed models' files there (SplashMover).
private struct SplashStorageSection: View {
    @ObservedObject var mover = SplashMover.shared
    @AppStorage(SplashStorage.key) private var chosen = ""
    @State private var asking: (destination: URL?, models: [String], bytes: Int64)?

    var body: some View {
        Section("Splash") {
            LabeledContent("Model Files") {
                HStack {
                    Text(SplashMover.short(SplashStorage.current) + (chosen.isEmpty ? " (default)" : ""))
                        .lineLimit(1).truncationMode(.middle).help(SplashStorage.current.path)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        panel.prompt = "Use This Folder"
                        if panel.runModal() == .OK, let url = panel.url { offer(url) }
                    }.disabled(mover.busy)
                    if !chosen.isEmpty { Button("Reset") { offer(nil) }.disabled(mover.busy) }
                }
            }
            Text("Where the Splash models you download keep their files, such as a folder on an external drive to save internal storage. A model loads more slowly from an external drive, and Splash reads parts of large models from the disk as it answers, so replies can be slower too, most over USB. The Splash app keeps downloading to its own place.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            status
        }
        .confirmationDialog(asking.map { "Move \($0.models.count) Splash model\($0.models.count == 1 ? "" : "s") (\(String(format: "%.1f GB", Double($0.bytes) / 1e9)))?" } ?? "",
                            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })) {
            if let asking {
                Button("Move Them") { Task { await mover.use(asking.destination, moveFiles: true) } }
                Button("Only New Downloads") { Task { await mover.use(asking.destination, moveFiles: false) } }
            }
        } message: {
            if let asking {
                Text("\(asking.models.joined(separator: ", ")) will run from \(SplashMover.short(asking.destination ?? SplashStorage.standard)). Nearloop copies the files, has Splash check them, and deletes the old ones only after that; nothing is downloaded again.")
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch mover.state {
        case .idle:
            EmptyView()
        case let .copying(done, total):
            HStack(spacing: 10) {
                ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                Text(String(format: "Copying %.1f of %.1f GB", Double(done) / 1e9, Double(total) / 1e9))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Button("Stop") { mover.cancel() }.controlSize(.small)
            }
        case let .linking(model):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Splash is checking \(model)…").font(.caption).foregroundStyle(.secondary)
            }
        case let .failed(why):
            Label(why, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        case let .finished(what):
            Label(what, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
        }
    }

    /// Asks whether to move the installed models' files too, when there are any; else just uses the folder.
    private func offer(_ destination: URL?) {
        let plan = mover.plan(destination)
        if plan.models.isEmpty {
            Task { await mover.use(destination, moveFiles: false) }
        } else {
            asking = (destination, plan.models, plan.bytes)
        }
    }
}

/// Nearloop's version and credits.
struct AboutSettings: View {
    @State private var engine = "…"
    @ObservedObject private var splash = SplashUpdater.shared

    var body: some View {
        Form {
            LabeledContent("Nearloop", value: "\(Updater.currentVersion) (\(Updater.currentBuild))")
            LabeledContent("Kapitsa") {
                HStack(spacing: 8) {
                    Text(engine).foregroundStyle(.secondary)
                    Button("Change…") { UserDefaults.standard.set(SettingsPage.Category.engine.rawValue, forKey: "settingsCategory") }
                        .controlSize(.small)
                }
            }
            if let runtime = splash.runtime {
                LabeledContent("Splash") {
                    HStack(spacing: 8) {
                        Text("\(runtime.version) · \(SplashEngineSection.installName(runtime))").foregroundStyle(.secondary)
                        if let notices = SplashEngineSection.notices(runtime) {
                            Button("Show Licence") { NSWorkspace.shared.activateFileViewerSelecting(notices) }.controlSize(.small)
                        }
                    }
                }
            }
            Text("Powered by Kapitsa, the open-source inference engine for Apple silicon by Nace AI, licensed under the Apache License 2.0. License and notices are included in the app bundle. This app is independent of the Kapitsa project. Splash, the optional second engine, is open source under the Apache License 2.0 too. Chat’s web search follows the design of oMLX’s, also under the Apache License 2.0.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Link("Kapitsa on GitHub", destination: URL(string: "https://github.com/nace-ai/kapitsa")!)
                Link("Published Benchmarks", destination: URL(string: "https://github.com/nace-ai/kapitsa#benchmarks")!)
                Link("Splash on GitHub", destination: URL(string: "https://github.com/\(SplashUpdate.repository)")!)
                Link("Nearloop on GitHub", destination: Updater.releasesPage.deletingLastPathComponent())
            }.font(.callout)
        }
        .formStyle(.grouped)
        .task {
            engine = await Task.detached { Kapitsa.version() }.value
            if !splash.looked { await splash.look() }
        }
    }
}

/// The Kapitsa engine the app runs: the bundled one, an installed one, or the latest commit built from source.
struct EngineSettings: View {
    @AppStorage("enginePath") private var engine = ""
    @AppStorage("fastProfile") private var fastProfile = false
    /// The picker's own selection: the engine, or the "Other…" entry while the file dialog is up.
    @State private var selection = ""
    @State private var version = "…"
    @State private var installed: [URL] = []
    /// What each engine in the picker says it is, by path ("" for the bundled copy).
    @State private var versions: [String: String] = [:]
    /// The last answer of `kapitsa update --check`, for an installed engine.
    @State private var check: Kapitsa.UpdateCheck?
    /// For an engine built from source: how far its checkout is behind main.
    @State private var sourceStatus: EngineSource.Status?
    @State private var updating = false
    /// The step of a source build under way, in a few words.
    @State private var buildStep = ""
    /// How the last update ended, in the engine's own words, until the next check.
    @State private var updateResult: String?
    /// What an update would bring, when there is one: the newest commits' subjects for a source build, the latest
    /// release's notes for an installed engine.
    @State private var whatsNew: [String] = []

    private static let other = "__other__"
    private var home: String { FileManager.default.homeDirectoryForCurrentUser.path }
    private func short(_ path: String) -> String { path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path }

    /// An engine by name: its version ("Kapitsa 0.2.39 (d387c2d)") and where it comes from.
    private func name(_ path: String, from origin: String) -> String {
        guard let version = versions[path] else { return "Kapitsa · \(origin)" }
        return version.prefix(1).uppercased() + version.dropFirst() + " · " + origin
    }
    /// Where an installed engine comes from, in a word or its folder.
    private func origin(_ path: String) -> String {
        if path.hasPrefix("/opt/homebrew/") || path.hasPrefix("/usr/local/Cellar/") || path == "/usr/local/bin/kapitsa" { return "Homebrew" }
        if EngineSource.checkout(of: URL(fileURLWithPath: path)) != nil { return "Built from Source, " + short(path) }
        return short(path)
    }

    /// What kind of engine is chosen; the actions below the rows follow from it.
    private enum Kind: Equatable {
        case bundled
        case installed
        /// Built from source in this checkout; `built` is false for Nearloop's own clone before its first build.
        case source(EngineSource.Checkout, built: Bool)
    }
    private var kind: Kind {
        // A kapitsa inside an app (this one's or another copy's) changes only with that app, like the bundled one.
        if engine.isEmpty || Kapitsa.insideApp(URL(fileURLWithPath: engine)) { return .bundled }
        let managed = EngineSource.managed
        if engine == managed.binary.path { return .source(managed, built: FileManager.default.isExecutableFile(atPath: engine)) }
        if let checkout = EngineSource.checkout(of: URL(fileURLWithPath: engine)) { return .source(checkout, built: true) }
        return .installed
    }
    /// The chosen engine is gone (uninstalled, or on a drive that is not connected): the bundled copy stands in.
    private var chosenMissing: Bool {
        if case .source(_, built: false) = kind { return false }
        return !engine.isEmpty && !FileManager.default.isExecutableFile(atPath: engine)
    }

    var body: some View {
        Form {
            Section {
                Picker("Engine", selection: $selection) {
                    Text(Kapitsa.bundled == nil ? "Bundled (not in this build)" : name("", from: "Bundled")).tag("")
                    ForEach(installed, id: \.path) { Text(name($0.path, from: origin($0.path))).tag($0.path) }
                    if !engine.isEmpty, engine != EngineSource.managed.binary.path, !installed.contains(where: { $0.path == engine }) {
                        Text(name(engine, from: origin(engine))).tag(engine)
                    }
                    let managed = EngineSource.managed.binary.path
                    Text(FileManager.default.isExecutableFile(atPath: managed) ? name(managed, from: "Built from Source") : "Kapitsa main · Build from Source").tag(managed)
                    Divider()
                    Text("Other…").tag(Self.other)
                }
                // A source engine not built yet shows what it will be, not the bundled copy standing in for it.
                if case .source(let checkout, built: false) = kind {
                    LabeledContent("Engine Path", value: short(checkout.binary.path))
                } else {
                    // The picker names the chosen engine; the version shows only when another one stands in for it.
                    if chosenMissing { LabeledContent("Engine in Use", value: version) }
                    LabeledContent("Engine Path", value: Kapitsa.binary.map { short($0.path) } ?? "Not Found")
                }
                LabeledContent("Engine Update") {
                    HStack(spacing: 8) {
                        if updating { ProgressView().controlSize(.small) }
                        Text(updateStatus).foregroundStyle(updateStatusColor)
                    }
                }
                if !whatsNew.isEmpty, !updating, updateResult == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("What's New").foregroundStyle(.secondary)
                        ForEach(Array(whatsNew.enumerated()), id: \.offset) { _, line in
                            Text("•  " + line).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                switch kind {
                case .bundled:
                    EmptyView()
                case .installed:
                    HStack {
                        Spacer()
                        Button("Check for Updates") { checkForUpdate() }.disabled(updating)
                        Button(updating ? "Updating…" : "Update") { update() }.disabled(updating || !updateAvailable)
                    }
                case .source(let checkout, let built):
                    HStack {
                        Spacer()
                        Button("Check for Updates") { checkForUpdate() }.disabled(updating)
                        Button(updating ? "Building…" : "Build") { build(checkout) }.disabled(updating || (built && !updateAvailable))
                    }
                }
            } header: {
                Text("Kapitsa")
            } footer: {
                Text(footer).foregroundStyle(chosenMissing ? .orange : .secondary)
            }
            Section {
                Picker("Kapitsa Mode", selection: $fastProfile) {
                    Text("Precise").tag(false)
                    Text("Fast").tag(true)
                }
            } footer: {
                Text(fastProfile
                     ? "Adds the speedups Kapitsa measured to change the output no more than the fastest other engine does for that model on that kind of Mac, such as 8-bit weights for 16-bit layers. Each applies only to the Macs and models it was measured on; elsewhere Fast runs as Precise. Takes effect at the next model load."
                     : "Every output matches the model’s reference within its measured noise. Fast adds the speedups Kapitsa measured to change the output no more than the fastest other engine does, on the Macs and models each was measured on. Takes effect at the next model load.")
                    .foregroundStyle(.secondary)
            }
            SplashEngineSection()
        }
        .formStyle(.grouped)
        .onAppear { selection = engine }
        .onChange(of: selection) { _, chosen in
            if chosen == Self.other { choose() } else if chosen != engine { engine = chosen }
        }
        // The Library lists what the engine runs and Discover what its catalog has: both are read again.
        .onChange(of: engine) { _, _ in Task { await AppStore.shared.scan(); await AppStore.shared.loadCatalog() } }
        .task(id: engine) {
            selection = engine; scan(); checkForUpdate()
            // A build started before this pane was last closed is still running: show it, and check once it ends.
            guard EngineSource.anyBuilding, !updating else { return }
            updating = true
            buildStep = "Building…"
            while EngineSource.anyBuilding, !Task.isCancelled { try? await Task.sleep(for: .seconds(2)) }
            if Task.isCancelled { return }
            updating = false; buildStep = ""
            scan()
            checkForUpdate()
            await AppStore.shared.scan()
            await AppStore.shared.loadCatalog()
        }
    }

    private var footer: String {
        if chosenMissing { return "\(short(engine)) is not an executable file; the bundled engine stands in until it is back." }
        switch kind {
        case .bundled where !engine.isEmpty:
            return "The kapitsa inside \(short(engine)). It changes only with that app, so there is nothing to update here."
        case .bundled:
            return "The engine that comes with Nearloop; it updates with the app. Another Kapitsa, installed with Homebrew, built by you, or built here from source, can take its place for the server, downloads, benchmarks and the coding agents, from the next model load on."
        case .installed:
            return "An installed Kapitsa, used in place of the one that comes with Nearloop. Check for Updates looks for its latest release and shows its notes; Update runs brew upgrade for a Homebrew install, and kapitsa update (its signed download from GitHub) otherwise. A loaded model keeps its engine until it is reloaded."
        case .source(let checkout, let built):
            return built
                ? "Built from source in \(short(checkout.source.path)). Check for Updates fetches main and lists the newest commits this checkout is missing; Build pulls main and rebuilds it in Release, with git and CMake from the login shell’s PATH. A loaded model keeps its engine until it is reloaded."
                : "Build clones nace-ai/kapitsa into \(short(checkout.source.path)), compiles the latest commit of main in Release (git and CMake from the login shell's PATH; minutes the first time) and runs it as the engine. Until then the bundled engine stands in."
        }
    }

    /// The Engine Update row, in a few words: what the check said, or how the update went.
    private var updateStatus: String {
        if updating { return buildStep.isEmpty ? "Updating the engine…" : buildStep }
        if let updateResult { return updateResult }
        switch kind {
        case .bundled: return Kapitsa.binary == nil ? "No engine" : "Updates with the app"
        case .source:
            switch sourceStatus {
            case .none: return "Checking main…"
            case .atLatest(let words), .behind(_, let words, _), .remote(let words), .unknown(let words): return words
            }
        case .installed:
            switch check {
            case .none: return "Checking…"
            case .upToDate(let words), .available(let words), .unknown(let words): return words
            }
        }
    }
    private var updateStatusColor: Color {
        if updating || updateResult != nil { return .secondary }
        switch kind {
        case .source:
            switch sourceStatus {
            case .behind, .remote: return .primary
            case .unknown: return .orange
            default: return .secondary
            }
        case .installed:
            switch check {
            case .available: return .primary
            case .unknown: return .orange
            default: return .secondary
            }
        default: return .secondary
        }
    }
    /// Something to install: a newer release for an installed engine, newer commits for a source build.
    private var updateAvailable: Bool {
        switch kind {
        case .bundled: return false
        case .source(_, built: false): return true
        case .source: if case .behind = sourceStatus { return true } else { return false }
        case .installed: if case .available = check { return true } else { return false }
        }
    }

    /// Reads the version and the installed copies off the main thread: both may run a shell or the engine.
    private func scan() {
        Task.detached {
            Kapitsa.refreshShellPath()
            let found = Kapitsa.installed, current = Kapitsa.version()
            // Every engine on offer is named by what it says it is, so two copies can be told apart.
            var named: [String: String] = [:]
            if let bundled = Kapitsa.bundled { named[""] = Kapitsa.version(of: bundled) }
            let chosen = UserDefaults.standard.string(forKey: "enginePath") ?? ""
            for path in found.map(\.path) + [chosen, EngineSource.managed.binary.path] where !path.isEmpty {
                named[path] = Kapitsa.version(of: URL(fileURLWithPath: path))
            }
            let names = named
            await MainActor.run { installed = found; version = current; versions = names }
        }
    }

    /// Asks whether there is something newer: for a source build, commits on main past this checkout; for an
    /// installed engine, a newer release; nothing for the bundled copy, which cannot change.
    private func checkForUpdate() {
        updateResult = nil
        check = nil
        sourceStatus = nil
        whatsNew = []
        switch kind {
        case .bundled:
            return
        case .source(_, built: false):
            Task.detached {
                let status = EngineSource.remote()
                await MainActor.run { sourceStatus = status }
            }
        case .source(let checkout, built: true):
            Task.detached {
                let status = EngineSource.check(checkout)
                let news: [String] = if case .behind(_, _, let subjects) = status { subjects } else { [] }
                await MainActor.run { sourceStatus = status; whatsNew = news }
            }
        case .installed:
            Task.detached {
                let answer = Kapitsa.checkForUpdate()
                // The release's notes say what the update brings; asked only when there is one.
                let news: [String] = if case .available = answer { EngineSource.releaseNotes() } else { [] }
                await MainActor.run { check = answer; whatsNew = news }
            }
        }
    }

    /// Updates an installed engine (Kapitsa.update) and reads the version again: the outcome names the version it
    /// went to, or says it was the latest already; a failure keeps the last line the updater printed.
    private func update() {
        updating = true
        updateResult = nil
        Task.detached {
            // The version as it is now, not as the pane last read it: the engine may have changed underneath.
            let before = Kapitsa.version()
            var outcome: String
            do {
                let result = try Kapitsa.update()
                let last = result.output.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                outcome = result.code == 0 ? "" : "Update failed (exit \(result.code)): \(last)"
            } catch {
                outcome = "Update failed: \(error.localizedDescription)"
            }
            let current = Kapitsa.version()
            let result = outcome.isEmpty ? (current == before ? "Already the latest: \(current)" : "Updated to \(current)") : outcome
            await MainActor.run { updating = false; updateResult = result; version = current; scan() }
            await AppStore.shared.scan()
            await AppStore.shared.loadCatalog()
        }
    }

    /// Pulls main (cloning first when the checkout is not there) and builds; the result is checked again at once.
    private func build(_ checkout: EngineSource.Checkout) {
        updating = true
        updateResult = nil
        buildStep = "Starting…"
        Task.detached {
            let failure: String?
            do {
                try EngineSource.update(checkout) { step in Task { @MainActor in buildStep = step } }
                failure = nil
            } catch {
                failure = "Build failed: \(error.localizedDescription)"
            }
            let current = Kapitsa.version()
            await MainActor.run {
                updating = false; buildStep = ""; version = current; scan()
                if let failure { updateResult = failure } else { checkForUpdate() }
            }
            await AppStore.shared.scan()
            await AppStore.shared.loadCatalog()
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.message = "Choose a kapitsa executable"
        panel.directoryURL = URL(fileURLWithPath: installed.first?.deletingLastPathComponent().path ?? "/opt/homebrew/bin")
        if panel.runModal() == .OK, let url = panel.url { engine = enginePath(for: url) }
        selection = engine
    }

    /// The path to keep for a file picked with Other…. The open panel resolves links, so Homebrew's
    /// /opt/homebrew/bin/kapitsa arrives as its versioned Cellar folder, which the next upgrade deletes: a file
    /// that is one of the installed engines keeps that engine's own path. The bundled copy is the default choice, and
    /// this app's `kapitsa` command can't be the engine, since it runs the engine chosen here.
    private func enginePath(for url: URL) -> String {
        let real = url.resolvingSymlinksInPath().path
        if Kapitsa.isCommand(url) {
            let alert = NSAlert()
            alert.messageText = "That is Nearloop’s own kapitsa command"
            alert.informativeText = "It runs the engine chosen here, so it can’t be the engine itself. Choose the kapitsa it should run instead."
            alert.runModal()
            return engine
        }
        if let bundled = Kapitsa.bundled, bundled.resolvingSymlinksInPath().path == real { return "" }
        if let match = installed.first(where: { $0.resolvingSymlinksInPath().path == real }) { return match.path }
        return url.path
    }
}


/// Settings › Images: the vision sidecar (Gemma 3 4B on llama.cpp) that describes images for models that can't
/// read them, in Chat and for the coding agents through the `image_tool` command.
struct ImagesSettings: View {
    @ObservedObject private var download = ImageSidecarDownload.shared
    @State private var on = Prefs.imageSidecar
    @State private var downloaded = ImageSidecar.downloaded
    @State private var unverified = ImageSidecar.unverified
    @State private var onDisk: Int64 = 0
    @State private var toolState = ImageSidecar.toolState
    @State private var serverUp = false

    private var home: String { FileManager.default.homeDirectoryForCurrentUser.path }
    private func short(_ url: URL) -> String { url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path }
    private func gigabytes(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }

    var body: some View {
        Form {
            Section {
                Toggle("Image Sidecar for Models That Can’t Read Images", isOn: Binding(get: { on }, set: toggle))
                    .disabled(!downloaded && !on)
            } footer: {
                Text(downloaded || on
                     ? "When the loaded model drops an attached image (Kapitsa says so in its log), Chat has \(ImageSidecar.modelName) describe it, with your question and what the conversation is about, and sends the model the description in the image’s place; a note under the reply shows what the sidecar saw. The coding agents get the same through the image_tool command. Everything runs on this Mac."
                     : "Download the vision model below to turn this on. Models that read images themselves are left alone.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Vision Model") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(ImageSidecar.modelName) · QAT Q4_0 · ggml-org")
                        Text("\(gigabytes(ImageSidecar.modelBytes + ImageSidecar.projectorBytes)) with its image projector").font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Runner") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("llama.cpp \(ImageSidecar.runnerBuild) · llama-server")
                        Text("\(ByteCountFormatter.string(fromByteCount: ImageSidecar.runnerBytes, countStyle: .file)) · macOS arm64 release").font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("On Disk") {
                    Text(downloaded ? "Downloaded and checked · \(gigabytes(onDisk))"
                         : unverified ? "Downloaded, not checked yet · \(gigabytes(onDisk))"
                         : onDisk > 0 ? "Partial · \(gigabytes(onDisk)) of \(gigabytes(ImageSidecar.totalBytes))" : "Not downloaded")
                        .foregroundStyle(.secondary)
                }
                if downloaded {
                    LabeledContent("Vision Server") {
                        HStack(spacing: 8) {
                            Text(serverUp ? "Running on 127.0.0.1:\(String(ImageSidecar.port)) · stops after 5 idle minutes" : "Not running · starts with the first image").foregroundStyle(.secondary)
                            if serverUp { Button("Stop") { ImageSidecar.stopServer(); Task { await checkServer() } }.controlSize(.small) }
                        }
                    }
                }
                if let job = download.job, job.showsProgress { DownloadProgressLine(job: job) }
                HStack {
                    Spacer()
                    if download.busy {
                        Button("Cancel") { download.cancel() }
                    } else if downloaded {
                        Button("Remove") { download.remove(); refresh() }
                    } else {
                        let resuming = download.job.map { job -> Bool in if case .failed = job.state { return true }; return job.state == .paused } ?? false
                        Button(resuming ? "Resume Download" : unverified ? "Verify" : "Download \(gigabytes(ImageSidecar.totalBytes))") { download.start() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } footer: {
                Text("Kept in \(short(ImageSidecar.folder)). The model comes from huggingface.co/\(ImageSidecar.modelRepo), the runner from llama.cpp’s GitHub releases; both resume where they stopped, and each file is checked against the SHA-256 pinned in this build before it is used.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        switch toolState {
                        case "installed": Label(short(ImageSidecar.toolURL), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case "outdated": Label("\(short(ImageSidecar.toolURL)) · older copy", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                        case "foreign": Label("\(short(ImageSidecar.toolURL)) is another program", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        default: Text("Not installed").foregroundStyle(.secondary)
                        }
                        Button(toolState == "installed" ? "Reinstall" : toolState == "outdated" ? "Update" : "Install") {
                            do { try ImageSidecar.installTool() } catch { AppStore.shared.errorMessage = error.localizedDescription }
                            refresh()
                        }.controlSize(.small).disabled(toolState == "foreign")
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "image_tool Command")
                        Text("Describes an image file in words. The agents below run it.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(ImageSidecar.instructionFiles) { file in
                    // Read from the file itself each time: the switch is the file's state, not a copy of it.
                    Toggle(isOn: Binding(get: { ImageSidecar.hasInstruction(file.url) }, set: { tell(file, $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.agent)
                            Text(verbatim: file.installed ? "Instructions file: \(short(file.url))" : "Not installed (no \(short(file.home)))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .disabled(!on || !file.installed)
                }
            } header: {
                Text("Coding Agents")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    // Why the switches are greyed out, while they are.
                    if !on {
                        Text(downloaded ? "Turn on the sidecar at the top to choose agents here."
                             : "Download the vision model above, then turn on the sidecar at the top, to choose agents here.")
                    }
                    Text("Each switch adds one line to that agent’s instructions file, telling it to run `image_tool` when it’s given an image it can’t see. Switching it off takes out just that line, and turning the sidecar off takes it out of every agent. The agents start the vision model on their own, so Nearloop needn’t be open. To use it yourself: `image_tool <image> \"<question>\"`.")
                }
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { refresh() }
        .onChange(of: download.revision) { _, _ in refresh() }
        .task {
            while !Task.isCancelled {
                await checkServer()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func toggle(_ value: Bool) {
        do {
            try ImageSidecar.setEnabled(value)
        } catch {
            AppStore.shared.errorMessage = error.localizedDescription
        }
        on = Prefs.imageSidecar
        refresh()
    }

    private func tell(_ file: ImageSidecar.InstructionFile, _ value: Bool) {
        do {
            try ImageSidecar.setInstruction(value, for: file)
        } catch {
            AppStore.shared.errorMessage = error.localizedDescription
        }
        refresh()
    }

    private func refresh() {
        on = Prefs.imageSidecar
        downloaded = ImageSidecar.downloaded
        unverified = ImageSidecar.unverified
        toolState = ImageSidecar.toolState
        Task.detached {
            let bytes = ImageSidecar.bytesOnDisk
            await MainActor.run { onDisk = bytes }
        }
    }

    private func checkServer() async {
        let up = await ImageSidecar.serverRunning()
        serverUp = up
    }
}

/// Which Splash Nearloop runs: the one it found, or a folder picked here (a Splash app, Homebrew's, the M1/M2
/// port's install folder, or any folder holding a Splash runtime). Back to the one found with Use Found Splash.
struct SplashFolderRow: View {
    let runtime: Splash.Runtime?
    @State private var problem: String?

    var body: some View {
        LabeledContent(runtime == nil ? "Splash Folder" : "Engine Path") {
            HStack(spacing: 8) {
                if let runtime {
                    Text((runtime.root.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(runtime.root.path)
                }
                if Prefs.splashFolder != nil {
                    Button("Use Found Splash") { use(nil) }
                        .help("Go back to the Splash Nearloop finds: the Splash app, Homebrew’s, its own, or the M1/M2 build.")
                }
                Button("Choose…") { choose() }
                    .help("Run a Splash you installed somewhere Nearloop doesn’t look, such as the M1/M2 build or your own copy.")
            }
        }
        if let problem {
            Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        // An app is a package, which the panel offers as a file.
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.message = "Choose a Splash app or a folder that holds Splash’s engine (its python, install and release.json)."
        panel.prompt = "Use This Splash"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Splash.runtimeRoot(picked: url) != nil else {
            problem = "\(url.lastPathComponent) isn’t a Splash: there’s no Splash engine in it (python, install and release.json)."
            return
        }
        use(url.path)
    }

    private func use(_ path: String?) {
        problem = nil
        Prefs.splashFolder = path
        Task { await SplashEngineInstaller.shared.rescan() }
    }
}

/// Splash, the optional second engine: which one Nearloop found and the model families it serves, as its own report
/// says, so it's clear what to install in Splash before it shows up in the Library.
struct SplashEngineSection: View {
    @ObservedObject private var updater = SplashUpdater.shared
    @AppStorage("keepSplashUpdated") private var keepUpdated = true
    @ObservedObject private var installer = SplashEngineInstaller.shared
    @State private var busy: String?
    @State private var confirmRemove = false
    @State private var engineBytes: Int64 = 0
    @AppStorage("splashEnergy") private var energy = SplashEnergy.high.rawValue
    @AppStorage("splashLighterWeights") private var lighterWeights = false
    @AppStorage("splashKeepCache") private var keepCache = true
    @AppStorage("splashIdleRelease") private var idleRelease = ""
    @AppStorage("splashFourBitKV") private var fourBitKV = false
    @AppStorage("splashStrictThinking") private var strictThinking = true
    @State private var energyNote: String?

    /// The waits offered besides Splash's own default and Never.
    private static let idleChoices = ["5m", "30m", "1h"]

    var body: some View {
        Group {
            Section {
                if !updater.looked {
                    HStack { ProgressView().controlSize(.small); Text("Looking for Splash…").foregroundStyle(.secondary) }
                } else if let runtime = updater.runtime {
                    let install = SplashUpdate.install(of: runtime)
                    LabeledContent("Version", value: "\(runtime.version) · " + Self.installName(runtime))
                    SplashFolderRow(runtime: runtime)
                    if install == .port {
                        Text("An unofficial build of Splash for M1 and M2 Macs, which official Splash doesn’t run on. It runs the same models; Nearloop uses it as you installed it and doesn’t update it.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    LabeledContent("Splash Update") {
                        HStack(spacing: 8) {
                            if updater.updating || updater.checking || (updater.check == nil && updater.result == nil) { ProgressView().controlSize(.small) }
                            Text(status(runtime)).foregroundStyle(statusColor)
                        }
                    }
                    if let release = updater.available, !release.notes.isEmpty, !updater.updating {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("What's New").foregroundStyle(.secondary)
                            ForEach(Array(release.notes.enumerated()), id: \.offset) { _, line in
                                Text("•  " + line).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if install.isOfficial {
                        HStack {
                            if let release = updater.available {
                                Link("Release Notes", destination: release.page).font(.callout)
                            }
                            Spacer()
                            Button("Check for Updates") { updater.recheck() }.disabled(updater.updating || updater.checking)
                            Button(updater.updating ? "Updating…" : "Update") { updater.update() }
                                .disabled(updater.updating || updater.available == nil)
                        }
                    }
                    if install.isOfficial {
                        Toggle("Keep Splash Up to Date", isOn: $keepUpdated)
                        if keepUpdated, updater.available != nil, !updater.updating, let busy {
                            Text("Installs by itself when Splash is idle; right now \(busy).")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if updater.options.contains("--gpu-share") {
                        Picker("Energy Mode", selection: Binding(get: { SplashEnergy(rawValue: energy) ?? .high }, set: { mode in
                            energy = mode.rawValue
                            energyNote = nil
                            Task { if await !SplashEnergy.choose(mode) { energyNote = "The loaded model couldn’t change now; it takes \(mode.title) at its next load." } }
                        })) {
                            ForEach(SplashEnergy.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Text(energyNote ?? (SplashEnergy(rawValue: energy) ?? .high).detail + " Changes a loaded model at once.")
                            .font(.caption).foregroundStyle(energyNote == nil ? Color.secondary : Color.orange)
                    }
                    if updater.options.contains("--persistent-cache") {
                        Toggle("Keep Prompt Cache Across Restarts", isOn: $keepCache)
                        Text(Prefs.diskCache == "0"
                             ? "The prompt cache is off in Settings › Storage, so there is nothing to keep."
                             : "Splash keeps the prompt cache on the SSD when the model stops or Nearloop quits, so a conversation you pick up later, such as a coding agent’s tomorrow, reads only what is new instead of everything again. It is saved as the model stops, which takes a few seconds, and serves the same model with the same settings. Takes effect at the next load.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if updater.options.contains("--weights") {
                        Toggle("Lighter 16-bit Weights", isOn: $lighterWeights)
                        Text("Splash loads the parts of a model stored in 16 bits in 8 bits instead (Q8_0): about half their memory, and often faster. It saves most on 16-bit and 8-bit models; a 4-bit model is mostly smaller already. Takes effect at the next load.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if updater.options.contains("--kv-format"), !updater.fourBitKVFamilies.isEmpty {
                        let usual = (updater.optionDefaults["--kv-format"] ?? "").filter(\.isNumber)
                        Toggle("4-Bit Context Memory", isOn: $fourBitKV)
                        Text("Splash keeps the conversation of \(ListFormatter.localizedString(byJoining: updater.fourBitKVFamilies)) models in 4 bits (NVFP4)\(usual.isEmpty ? "" : " instead of \(usual)"), a format it offers only for models made to use it: a little over half the memory, so a longer conversation fits. Other models are unchanged. Takes effect at the next load, which starts with an empty prompt cache.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if updater.options.contains("--idle-release") {
                        let standard = updater.optionDefaults["--idle-release"].flatMap(Splash.readableDuration)
                        Picker("Free Memory When Idle", selection: $idleRelease) {
                            Text(standard.map { "After \($0.capitalized) (Splash’s Default)" } ?? "Splash’s Default").tag("")
                            ForEach(Self.idleChoices.filter { Splash.readableDuration($0) != standard }, id: \.self) { wait in
                                Text("After " + (Splash.readableDuration(wait) ?? wait).capitalized).tag(wait)
                            }
                            Text("Never").tag("off")
                        }
                        Text(idleRelease == "off"
                             ? "Splash keeps the model in memory until it stops. Takes effect at the next load."
                             : "When no request comes for this long, Splash frees the model’s memory for other apps. The model stays loaded: the next request reads it back from the SSD, which takes about as long as loading it, and Home says when it’s waiting. Takes effect at the next load.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if updater.options.contains("--strict-thinking") {
                        Toggle("Strict Thinking for Agents", isOn: $strictThinking)
                        Text("Some reasoning models end a turn while still thinking, which leaves a coding agent a reply of reasoning alone, with no answer or tool call. With this on, Splash keeps such a turn going until its thinking closes. It applies to requests that offer tools, such as a coding agent’s turns and Chat with Search on. Takes effect at the next load.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if SplashUpdate.install(of: runtime) == .nearloop {
                        LabeledContent("On Disk", value: engineBytes > 0 ? ByteCountFormatter.string(fromByteCount: engineBytes, countStyle: .file) : "…")
                        HStack {
                            if installer.working, installer.step == "Removing…" { ProgressView().controlSize(.small); Text("Removing…").foregroundStyle(.secondary) }
                            if let problem = installer.problem, !installer.working { Text(problem).foregroundStyle(.orange) }
                            Spacer()
                            Button("Remove Splash Engine…") { confirmRemove = true }.disabled(installer.working || updater.updating)
                        }
                    }
                } else {
                    LabeledContent("Splash") {
                        HStack(spacing: 8) { Text("Not installed").foregroundStyle(.secondary); SplashCheckAgain() }
                    }
                    SplashInstallControls()
                    SplashFolderRow(runtime: nil)
                }
            } header: {
                Text("Splash")
            } footer: {
                Text(updater.runtime.map { !SplashUpdate.install(of: $0).isOfficial } == true
                     ? "Nearloop runs this Splash as it is installed and doesn’t update it: install a newer one the way this one was installed, and Nearloop uses it. Use Found Splash goes back to the official Splash, if this Mac has one."
                     : updater.runtime == nil
                     ? "Splash is an optional second engine (github.com/\(SplashUpdate.repository)). Nearloop can install it for you from Splash’s own app download, signed by Splash’s developer and notarized by Apple, keeping only the engine, in Nearloop’s own folder. The Splash app or Homebrew’s splash work too, if you have one."
                     : "Nearloop checks for a newer Splash when it opens and once a day. With Keep Splash Up to Date on, it installs by itself once no Splash model is loaded and the Splash app is closed, and Home says so; otherwise Home offers it. Update installs it the way this Splash was installed: the Splash app or Nearloop’s own engine from Splash’s release download, signed by its developer and checked against its published checksum; Homebrew’s with brew upgrade.")
                    .foregroundStyle(.secondary)
            }
            if updater.runtime != nil {
                Section {
                    if updater.families.isEmpty, updater.silent {
                        HStack {
                            Text("This Splash didn’t answer in time. The Mac may be busy; Nearloop asks it again.").foregroundStyle(.secondary)
                            Spacer()
                            SplashCheckAgain()
                        }
                    } else if updater.families.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("This Splash doesn’t run on this Mac, so its models aren’t offered.").foregroundStyle(.orange)
                                Spacer()
                                SplashCheckAgain()
                            }
                            if let problem = updater.deviceProblem {
                                Text(problem).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if SplashPort.mayHelp(updater.deviceProblem, of: updater.runtime) { SplashPortAdvice() }
                        }
                    } else {
                        ForEach(updater.families, id: \.name) { family in
                            LabeledContent(family.name, value: shortTokens(family.context) + " context")
                        }
                    }
                } header: {
                    Text("Models Splash Runs")
                } footer: {
                    if !updater.families.isEmpty {
                        Text("Download them in Discover › Splash; models installed with the Splash app or splash serve show in the Library too.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task {
            if updater.looked {
                await installer.refresh(found: await Task.detached { Splash.findRuntime() }.value)
            } else {
                await updater.look()
            }
            if updater.check == nil, !updater.checking, updater.result == nil { await updater.checkNow() }
            if let runtime = updater.runtime { busy = await updater.busyReason(runtime) }
            engineBytes = await Task.detached { SplashInstall.bytesOnDisk }.value
        }
        .onChange(of: installer.changes) { _, _ in Task { engineBytes = await Task.detached { SplashInstall.bytesOnDisk }.value } }
        .confirmationDialog("Remove Splash’s engine?", isPresented: $confirmRemove) {
            Button("Remove Splash Engine", role: .destructive) { installer.remove() }
        } message: {
            Text("Nearloop deletes the engine it installed. Your Splash models stay, and Splash can be installed again from Discover › Splash.")
        }
    }

    static func installName(_ runtime: Splash.Runtime) -> String {
        switch SplashUpdate.install(of: runtime) {
        case .app: return "Splash app"
        case .homebrew: return "Homebrew"
        case .nearloop: return "Installed by Nearloop"
        case .port: return "Unofficial M1/M2 build"
        case .other: return Splash.chosenRoot.map { $0.path == runtime.root.standardizedFileURL.path } == true ? "Your folder" : "Installed"
        }
    }

    /// Splash's licence and third-party notices, as the runtime ships them.
    static func notices(_ runtime: Splash.Runtime) -> [URL]? {
        let files = ["LICENSE", "THIRD_PARTY_NOTICES"].map { runtime.root.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return files.isEmpty ? nil : files
    }

    private func status(_ runtime: Splash.Runtime) -> String {
        if updater.updating { return updater.step.isEmpty ? "Updating Splash…" : updater.step }
        if let result = updater.result, updater.failed || updater.available == nil { return result }
        if updater.checking { return "Checking…" }
        switch updater.check {
        case .none: return "Checking…"
        case .upToDate(let words), .unknown(let words): return words
        case .available(let release): return "\(runtime.version) → \(release.version) available"
        }
    }
    private var statusColor: Color {
        if updater.updating { return .secondary }
        if updater.failed { return .orange }
        switch updater.check {
        case .available: return .primary
        case .unknown: return .orange
        default: return .secondary
        }
    }
}
