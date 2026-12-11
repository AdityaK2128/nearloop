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

    /// The one to suggest: the most downloaded that runs here and hears the Mac's language.
    var suggested: String? {
        ordered.first { $0.runsHere && $0.covers(Self.language) == true }?.id
    }

    func load() {
        guard !loading else { return }
        guard let helper = Self.helper else { problem = "This build of Nearloop doesn’t include the speech models."; return }
        loading = true
        problem = nil
        Task.detached {
            let result = Self.run(helper, ["catalog", Self.folder.path])
            let models = result.flatMap { try? JSONDecoder().decode([SpeechModel].self, from: $0) }
            await MainActor.run {
                self.loading = false
                if let models { self.models = models } else { self.problem = "Couldn’t list the speech models." }
            }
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
        var buffer = Data()
        var failure: String?
        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            buffer += chunk
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if let progress = object["progress"] as? Double {
                    Task { @MainActor in if self.downloading[id] != nil { self.downloading[id] = min(1, max(0, progress)) } }
                }
                if let error = object["error"] as? String { failure = error }
            }
        }
        process.terminationHandler = { process in
            let ok = process.terminationStatus == 0
            Task { @MainActor in
                let cancelled = self.downloads[id] == nil
                self.downloads[id] = nil
                self.downloading[id] = nil
                if ok {
                    self.load()
                    done()
                } else if !cancelled {
                    self.problem = failure ?? "The download didn’t finish. Check the connection and try again."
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

/// A downloaded speech model, run by the helper: this side records, the helper hears.
final class ModelDictation: DictationEngine {
    private let model: String
    private let audio = AVAudioEngine()
    private var process: Process?
    private var input: FileHandle?
    private var tapped = false
    private var done = false
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    init(_ model: String) { self.model = model }

    func start(heard: @escaping (String) -> Void, ended: @escaping (Error?) -> Void) throws {
        guard let helper = SpeechCatalog.helper else { throw DictationError.modelMissing }
        let inputNode = audio.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.noMicrophone }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw DictationError.noMicrophone }

        let process = Process()
        process.executableURL = helper
        process.arguments = ["listen", model, SpeechCatalog.folder.path]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        var buffer = Data()
        var failure: String?
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { handle.readabilityHandler = nil; return }
            buffer += chunk
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if let text = object["text"] as? String {
                    DispatchQueue.main.async { if !self.done { heard(text) } }
                }
                if let error = object["error"] as? String { failure = error }
            }
        }
        process.terminationHandler = { process in
            let status = process.terminationStatus
            DispatchQueue.main.async {
                guard !self.done else { return }
                self.done = true
                self.stopAudio()
                ended(status == 0 ? nil : NSError(domain: "Dictation", code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: failure ?? "The speech model stopped unexpectedly."]))
            }
        }
        try process.run()
        self.process = process
        input = stdin.fileHandleForWriting

        // The microphone's audio, as 16 kHz mono samples, goes to the helper as it comes.
        let writer = stdin.fileHandleForWriting
        let target = self.target
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / format.sampleRate) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
            var given = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, converted.frameLength > 0, let samples = converted.floatChannelData else { return }
            let data = Data(bytes: samples[0], count: Int(converted.frameLength) * MemoryLayout<Float>.size)
            try? writer.write(contentsOf: data)
        }
        tapped = true
        audio.prepare()
        do { try audio.start() } catch { cancel(); throw error }
    }

    func finish() {
        stopAudio()
        // The end of the audio tells the helper to write the final text and exit.
        try? input?.close()
        input = nil
    }

    func cancel() {
        done = true
        stopAudio()
        try? input?.close()
        input = nil
        process?.terminate()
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
        Button { dictation.toggle(owner, text: $text) } label: {
            Image(systemName: on ? "mic.fill" : "mic").font(.system(size: size))
                .foregroundStyle(on ? Color.red : Color.secondary)
                .symbolEffect(.pulse, isActive: on)
        }
        .buttonStyle(.borderless)
        .help(on ? "Stop Dictation" : "Dictate (recognized on this Mac). Right-click to choose the speech model.")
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
                    ProgressView(value: progress).frame(width: 70)
                    Button { catalog.cancelDownload(model.id) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Stop Downloading")
                }
            } else if model.installed {
                HStack(spacing: 6) {
                    Button("Use") { Dictation.shared.choose(model.id) }
                    Button { catalog.remove(model) } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Move to Trash")
                }
            } else {
                Button("Download") { catalog.download(model.id) { Dictation.shared.choose(model.id) } }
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
                        Text("Suggested").font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15))).foregroundStyle(Color.accentColor)
                            .fixedSize()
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
