import AppKit
import AVFoundation
import SwiftUI

/// A speech model Nearloop's helper (nearloop-speech) can download and run, as the helper describes it: its name and
/// folder from the speech library, its languages, popularity and download size from Hugging Face.
struct SpeechModel: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let repo: String
    let path: String
    let runsHere: Bool
    var needs: String?
    var installed: Bool
    var installedBytes: Int?
    var languages: [String]?
    var downloads: Int?
    var bytes: Int?

    /// Whether it hears `language` (an ISO code such as "en"); nil when Hugging Face didn't say.
    func covers(_ language: String) -> Bool? {
        languages.map { $0.contains { $0.lowercased().hasPrefix(language.lowercased()) } }
    }

    /// "English", or "25 languages".
    var languageSummary: String? {
        guard let languages, !languages.isEmpty else { return nil }
        if languages.count == 1 { return Locale.current.localizedString(forLanguageCode: languages[0]) ?? languages[0] }
        return "\(languages.count) languages"
    }

    var languageList: String {
        (languages ?? []).compactMap { Locale.current.localizedString(forLanguageCode: $0) }.joined(separator: ", ")
    }
}

/// The downloadable speech models, their downloads and their removal.
@MainActor final class SpeechCatalog: ObservableObject {
    static let shared = SpeechCatalog()

    @Published private(set) var models: [SpeechModel] = []
    @Published private(set) var loading = false
    @Published private(set) var problem: String?
    /// Downloads under way, by model id: how far along, 0 to 1.
    @Published private(set) var downloading: [String: Double] = [:]
    private var downloads: [String: Process] = [:]

    /// The helper bundled in the app; nil in a build without it.
    nonisolated static var helper: URL? {
        Bundle.main.url(forAuxiliaryExecutable: "nearloop-speech").flatMap {
            FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil
        }
    }

    /// Where downloaded speech models are kept: Application Support/Nearloop/Speech.
    nonisolated static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nearloop/Speech", isDirectory: true)
    }

    /// The Mac's language, as an ISO code.
    nonisolated static var language: String { Locale.current.language.languageCode?.identifier ?? "en" }

    /// The models in the order to offer them: those that run on this Mac and hear its language first, the most
    /// downloaded of each first.
    var ordered: [SpeechModel] {
        models.sorted { a, b in
            func rank(_ m: SpeechModel) -> Int { (m.runsHere ? 0 : 2) + (m.covers(Self.language) == false ? 1 : 0) }
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            return (a.downloads ?? 0) > (b.downloads ?? 0)
        }
    }

    /// The one marked Recommended: the most downloaded that runs here and hears the Mac's language.
    var suggested: String? {
        ordered.first { $0.runsHere && $0.covers(Self.language) == true }?.id
    }

    /// The last list read with Hugging Face's facts, shown at once the next time and kept for when it can't be reached.
    nonisolated static var saved: URL { folder.appendingPathComponent("models.json") }

    func load() {
        guard !loading else { return }
        guard let helper = Self.helper else { problem = "This build of Nearloop doesn’t include the speech models."; return }
        if models.isEmpty, let data = try? Data(contentsOf: Self.saved),
           let earlier = try? JSONDecoder().decode([SpeechModel].self, from: data) {
            models = earlier
        }
        loading = true
        problem = nil
        let earlier = models
        Task.detached {
            let result = Self.run(helper, ["catalog", Self.folder.path])
            let fresh = result.flatMap { try? JSONDecoder().decode([SpeechModel].self, from: $0) }
            let models = fresh.map { Self.filling($0, from: earlier) }
            if let models, let data = try? JSONEncoder().encode(models) {
                try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                try? data.write(to: Self.saved, options: .atomic)
            }
            await MainActor.run {
                self.loading = false
                if let models { self.models = models } else if self.models.isEmpty { self.problem = "Couldn’t list the speech models." }
            }
        }
    }

    /// `fresh`, with what Hugging Face said last time where it couldn't be asked now (offline): languages,
    /// popularity and size. What is on this Mac always comes from `fresh`.
    nonisolated static func filling(_ fresh: [SpeechModel], from earlier: [SpeechModel]) -> [SpeechModel] {
        fresh.map { model in
            guard let old = earlier.first(where: { $0.id == model.id }) else { return model }
            var model = model
            model.languages = model.languages ?? old.languages
            model.downloads = model.downloads ?? old.downloads
            model.bytes = model.bytes ?? old.bytes
            return model
        }
    }

    /// Downloads `id`, then calls `done` on success.
    func download(_ id: String, done: @escaping () -> Void) {
        guard downloading[id] == nil, let helper = Self.helper else { return }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["download", id, Self.folder.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        downloading[id] = 0
        problem = nil
        let lines = HelperLines(out) { object in
            if let progress = object["progress"] as? Double {
                Task { @MainActor in if self.downloading[id] != nil { self.downloading[id] = min(1, max(0, progress)) } }
            }
        }
        process.terminationHandler = { process in
            let ok = process.terminationStatus == 0
            // The helper's last lines, its error among them, can still be on their way when it exits.
            if !ok { lines.waitForEnd() }
            let error = lines.error
            Task { @MainActor in
                // A download cancelled, or replaced by a new one for the same model, changes nothing of the new one.
                let current = self.downloads[id] === process
                if current {
                    self.downloads[id] = nil
                    self.downloading[id] = nil
                }
                if ok {
                    self.load()
                    if current { done() }
                } else if current {
                    self.problem = error ?? "The download didn’t finish. Check the connection and try again."
                }
            }
        }
        do {
            try process.run()
            downloads[id] = process
        } catch {
            downloading[id] = nil
            problem = error.localizedDescription
        }
    }

    func cancelDownload(_ id: String) {
        guard let process = downloads[id] else { return }
        downloads[id] = nil
        downloading[id] = nil
        process.terminate()
    }

    /// Moves a downloaded model to the Trash; dictation asks for a model again if it was the one in use.
    func remove(_ model: SpeechModel) {
        if SpeechHelper.current?.model == model.id { SpeechHelper.current?.stop() }
        try? FileManager.default.trashItem(at: URL(fileURLWithPath: model.path), resultingItemURL: nil)
        if Dictation.choice == model.id { Dictation.choice = nil }
        load()
    }

    nonisolated static func run(_ helper: URL, _ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}

/// The helper's output, one JSON object a line, handed to `each` as it arrives; the last error it reported is kept.
final class HelperLines: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lastError: String?
    private let ended = DispatchSemaphore(value: 0)
    var error: String? { lock.lock(); defer { lock.unlock() }; return lastError }

    init(_ pipe: Pipe, each: @escaping ([String: Any]) -> Void) {
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; ended.signal(); return }
            for object in take(chunk) {
                if let message = object["error"] as? String { lock.lock(); lastError = message; lock.unlock() }
                each(object)
            }
        }
    }

    /// Waits, off the main thread, until the output has ended and every line in it has been read, or `seconds` have
    /// passed: a process's exit can be reported before its last lines are.
    func waitForEnd(seconds: Double = 2) {
        if ended.wait(timeout: .now() + seconds) == .success { ended.signal() }  // a later wait returns at once
    }

    /// The whole lines in what has arrived so far, as objects; a partial line waits for the rest.
    func take(_ chunk: Data) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        buffer += chunk
        var objects: [[String: Any]] = []
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[buffer.startIndex..<end]
            buffer.removeSubrange(buffer.startIndex...end)
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { objects.append(object) }
        }
        return objects
    }
}

/// The helper running a speech model, kept between dictations for `keepAlive` so a model that is slow to load
/// (some compressed ones are prepared for the Neural Engine at every load) does so once. It stops when idle that
/// long, when another model is chosen, and when Nearloop quits (its input closes). Used on the main thread.
final class SpeechHelper {
    static var current: SpeechHelper?
    static let keepAlive: TimeInterval = 5 * 60

    let model: String
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var lines: HelperLines?
    /// Writes to the helper in order, off the audio thread.
    private let writes = DispatchQueue(label: "nearloop.speech.writes")
    /// The number the helper gives the next dictation: one per dictation ended or dropped.
    private(set) var next = 0
    /// What the dictation under way gets: its lines (by number), and the helper's end.
    var onLine: (([String: Any]) -> Void)?
    var onExit: ((String?) -> Void)?
    /// Whether the model has loaded; `onReady` is called when it does.
    private(set) var ready = false
    var onReady: (() -> Void)?
    private var idle: DispatchWorkItem?

    /// The helper for `model`: the running one, or a new one in its place.
    static func obtain(_ model: String) throws -> SpeechHelper {
        if let current, current.model == model, current.process.isRunning {
            current.idle?.cancel()
            return current
        }
        current?.stop()
        let helper = try SpeechHelper(model)
        current = helper
        return helper
    }

    private init(_ model: String) throws {
        guard let url = SpeechCatalog.helper else { throw DictationError.modelMissing }
        self.model = model
        process.executableURL = url
        process.arguments = ["listen", model, SpeechCatalog.folder.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        lines = HelperLines(output) { [weak self] object in
            DispatchQueue.main.async {
                guard let self else { return }
                if object["ready"] as? Bool == true {
                    self.ready = true
                    self.onReady?()
                    self.onReady = nil
                }
                self.onLine?(object)
            }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if SpeechHelper.current === self { SpeechHelper.current = nil }
                self.onExit?(self.lines?.error)
                self.onExit = nil
            }
        }
        try process.run()
    }

    /// Starts a dictation; its lines carry the number returned.
    func begin() -> Int {
        idle?.cancel()
        return next
    }

    /// Audio for the dictation under way: 16 kHz mono Float32 bytes.
    func send(_ audio: Data) {
        guard !audio.isEmpty else { return }
        frame(UInt32(audio.count), audio)
    }

    /// Ends the dictation under way: its final text follows. `dropping` asks for none.
    func end(dropping: Bool = false) {
        frame(dropping ? UInt32.max : 0, Data())
        next += 1
        idle?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.stop() }
        idle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepAlive, execute: item)
    }

    func stop() {
        idle?.cancel()
        writes.async { try? self.input.fileHandleForWriting.close() }
        if Self.current === self { Self.current = nil }
        // The closed input ends it; one that doesn't is stopped.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [process] in if process.isRunning { process.terminate() } }
    }

    private func frame(_ count: UInt32, _ body: Data) {
        var header = count.littleEndian
        let data = Data(bytes: &header, count: 4) + body
        let handle = input.fileHandleForWriting
        writes.async { try? handle.write(contentsOf: data) }
    }
}

/// A downloaded speech model, run by the helper: this side records, the helper hears.
final class ModelDictation: DictationEngine {
    private let model: String
    private let audio = AVAudioEngine()
    private var helper: SpeechHelper?
    private var number = 0
    private var tapped = false
    private var done = false
    private var finished = false
    private let target = ModelDictation.helperFormat
    /// Told true while the model loads (what is said meanwhile is kept and heard once it has), false once it has.
    private let starting: (Bool) -> Void

    init(_ model: String, starting: @escaping (Bool) -> Void = { _ in }) {
        self.model = model
        self.starting = starting
    }

    func start(heard: @escaping (String) -> Void, ended: @escaping (Error?) -> Void) throws {
        let inputNode = audio.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.noMicrophone }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw DictationError.noMicrophone }
        let helper = try SpeechHelper.obtain(model)
        self.helper = helper
        number = helper.begin()
        let number = self.number
        helper.onLine = { [weak self] object in
            guard let self, !self.done, object["n"] as? Int == number, let text = object["text"] as? String else { return }
            heard(text)
            if object["final"] as? Bool == true {
                self.done = true
                ended(nil)
            }
        }
        if !helper.ready {
            starting(true)
            helper.onReady = { [starting] in starting(false) }
        }
        helper.onExit = { [weak self] error in
            self?.starting(false)
            guard let self, !self.done else { return }
            self.done = true
            self.stopAudio()
            ended(NSError(domain: "Dictation", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: error ?? "The speech model stopped unexpectedly."]))
        }

        // The microphone's audio, as 16 kHz mono samples, goes to the helper as it comes.
        let target = self.target
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            VoiceLevel.shared.report(buffer)
            if let data = Self.samples(buffer, converter: converter, to: target) { helper.send(data) }
        }
        tapped = true
        audio.prepare()
        do { try audio.start() } catch { cancel(); throw error }
    }

    /// One buffer of the microphone's audio as the helper takes it: 16 kHz mono Float32 bytes. The converter keeps
    /// its place between buffers, so a stream converts as one piece.
    static func samples(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, to target: AVAudioFormat) -> Data? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var given = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, converted.frameLength > 0, let samples = converted.floatChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(converted.frameLength) * MemoryLayout<Float>.size)
    }

    static let helperFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    func finish() {
        // A second click while the final text is on its way ends nothing more.
        guard !finished else { return }
        finished = true
        stopAudio()
        // The end of the dictation tells the helper to write the final text.
        helper?.end()
    }

    func cancel() {
        guard !done else { return }
        done = true
        stopAudio()
        // Already ended, its final text is simply ignored; otherwise the helper is told to drop it.
        if !finished { helper?.end(dropping: true) }
        finished = true
    }

    private func stopAudio() {
        if audio.isRunning { audio.stop() }
        if tapped { audio.inputNode.removeTap(onBus: 0); tapped = false }
    }
}

/// The mic button beside a text field: click to dictate into it, click again to stop. The first click shows the
/// speech models to choose from; a right-click shows them again.
struct MicButton: View {
    /// Which field this is, so only its button shows it listening.
    let owner: String
    @Binding var text: String
    var size: CGFloat = 13
    @ObservedObject private var dictation = Dictation.shared

    var body: some View {
        let on = dictation.listening == owner
        let starting = on && dictation.starting
        Button { dictation.toggle(owner, text: $text) } label: {
            Image(systemName: on ? "mic.fill" : "mic").font(.system(size: size))
                .foregroundStyle(starting ? Color.orange : on ? Color.red : Color.secondary)
                .symbolEffect(.pulse, isActive: on)
        }
        .buttonStyle(.borderless)
        .help(starting ? "Starting the speech model… Keep talking: what you say now is kept."
              : on ? "Stop Dictation" : "Dictate (recognized on this Mac). Right-click to choose the speech model.")
        .contextMenu {
            Button("Choose Speech Model…") { dictation.chooseModel(owner, text: $text) }
        }
        .popover(isPresented: Binding(get: { dictation.choosing == owner }, set: { if !$0, dictation.choosing == owner { dictation.choosing = nil } }),
                 arrowEdge: .top) {
            SpeechModelChooser()
        }
    }
}

/// The speech models to dictate with: macOS's own, and the ones to download, with their languages and sizes.
struct SpeechModelChooser: View {
    @ObservedObject private var catalog = SpeechCatalog.shared
    @State private var appleWorks: Bool?

    private var languageName: String {
        Locale.current.localizedString(forLanguageCode: SpeechCatalog.language) ?? SpeechCatalog.language
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Dictation").font(.headline)
                Text("Speak instead of typing. Your voice is turned into text on this Mac, and nothing you say leaves it.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            row(title: "Apple Dictation", chosen: Dictation.choice == Dictation.apple,
                detail: appleWorks == false ? "Not available for \(languageName) on this Mac" : "Built into macOS · No download") {
                Button("Use") { Dictation.shared.choose(Dictation.apple) }.disabled(appleWorks == false)
            }
            Divider()
            Text("Speech models to download").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if catalog.loading && catalog.models.isEmpty {
                HStack { ProgressView().controlSize(.small); Text("Looking up models…").font(.caption).foregroundStyle(.secondary) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(catalog.ordered) { model in modelRow(model) }
                }
            }
            // A scroll view takes no height of its own in a popover; it gets room for every row, up to a limit.
            .frame(height: min(380, CGFloat(catalog.models.count) * 50))
            if let problem = catalog.problem {
                Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 440)
        .onAppear {
            catalog.load()
            appleWorks = AppleDictation.available
        }
    }

    @ViewBuilder private func modelRow(_ model: SpeechModel) -> some View {
        let covers = model.covers(SpeechCatalog.language)
        let size = (model.installed ? model.installedBytes : model.bytes).map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        let detail = [model.languageSummary, size].compactMap { $0 }.joined(separator: " · ")
        let note: String? = !model.runsHere ? "Needs \(model.needs ?? "a newer macOS")"
            : covers == false ? "Doesn’t hear \(languageName)" : nil
        row(title: model.name, chosen: Dictation.choice == model.id, suggested: catalog.suggested == model.id,
            detail: detail, note: note, help: model.languageList) {
            if let progress = catalog.downloading[model.id] {
                HStack(spacing: 6) {
                    // The helper reports the files' download up to 99%; after that, Core ML prepares the model for
                    // this Mac's Neural Engine, which takes from seconds to minutes the first time.
                    if progress >= 0.99 {
                        ProgressView().controlSize(.small)
                        Text("Preparing…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ProgressView(value: progress).frame(width: 70)
                    }
                    Button { catalog.cancelDownload(model.id) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Stop Downloading")
                }
            } else if model.installed {
                HStack(spacing: 6) {
                    Button("Use") { Dictation.shared.choose(model.id, at: model.path) }
                    Button { catalog.remove(model) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Move to Trash")
                }
            } else {
                Button("Download") { catalog.download(model.id) { Dictation.shared.choose(model.id, at: model.path) } }
                    .disabled(!model.runsHere)
            }
        }
    }

    private func row<Trailing: View>(title: String, chosen: Bool, suggested: Bool = false, detail: String, note: String? = nil,
                                     help: String = "", @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: chosen ? "checkmark.circle.fill" : "circle").foregroundStyle(chosen ? Color.accentColor : Color.secondary.opacity(0.4))
            VStack(alignment: .leading, spacing: 2) {
                // The name keeps its line; the trailing buttons are what give way.
                Text(title).font(.body.weight(.medium)).lineLimit(1)
                HStack(spacing: 6) {
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize().help(help) }
                    if suggested {
                        Text("Recommended").font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15))).foregroundStyle(Color.accentColor)
                            .fixedSize()
                            .help("The most downloaded speech model on Hugging Face that runs on this Mac and hears \(languageName).")
                    }
                }
                if let note { Text(note).font(.caption).foregroundStyle(.orange) }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            trailing().controlSize(.small).fixedSize()
        }
    }
}
