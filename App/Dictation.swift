import AppKit
import AVFoundation
import Speech
import SwiftUI

/// Something that turns speech into text on this Mac. Apple's on-device recognizer is the one today; a downloaded
/// speech model with its own engine can take its place behind this without the buttons changing.
protocol DictationEngine: AnyObject {
    /// Starts listening. `heard` gets everything said so far, each time it changes; `ended` is called once, when the
    /// engine stops: with an error only if listening failed, not when it simply ran out of speech.
    func start(heard: @escaping (String) -> Void, ended: @escaping (Error?) -> Void) throws
    /// Stops listening and lets the last words be written.
    func finish()
    /// Stops at once, dropping what wasn't written yet.
    func cancel()
}

enum DictationError: LocalizedError {
    case microphoneDenied, speechDenied, unavailable, notOnDevice, noMicrophone, modelMissing

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Nearloop isn’t allowed to use the microphone."
        case .speechDenied: "Nearloop isn’t allowed to use speech recognition."
        case .unavailable: "Speech recognition isn’t available for your language right now."
        case .notOnDevice: "This Mac can’t recognize speech in your language on the device, and Nearloop doesn’t send your voice online."
        case .noMicrophone: "No microphone was found."
        case .modelMissing: "The speech model for dictation isn’t on this Mac anymore. Choose one again from the mic button."
        }
    }

    /// The System Settings pane that changes it, for the two a person can allow there.
    var settingsURL: URL? {
        switch self {
        case .microphoneDenied: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .speechDenied: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        default: nil
        }
    }
}

/// Dictation into a text field: one at a time, for whichever field's mic button started it.
@MainActor final class Dictation: ObservableObject {
    static let shared = Dictation()

    /// The field listening now, by the name its button gave; nil when none is.
    @Published private(set) var listening: String?
    /// Whether the speech model is still loading for the dictation under way.
    @Published private(set) var starting = false
    /// The field whose button shows the choice of speech models now; nil when none does.
    @Published var choosing: String? { didSet { if choosing == nil { pending = nil } } }
    /// The field to start dictating into once a model is chosen, while its button shows the choice: closing that
    /// calls it off, or a download ending minutes later would turn the microphone on.
    private var pending: (owner: String, text: Binding<String>)?

    /// The speech model dictation uses: `apple` for macOS's own, else a downloaded one's id; nil until one is chosen.
    static let choiceKey = "dictationModel"
    static let apple = "apple"
    static var choice: String? {
        get { UserDefaults.standard.string(forKey: choiceKey) }
        set { UserDefaults.standard.set(newValue, forKey: choiceKey) }
    }
    /// Where the chosen downloaded model lives, so a model removed since is noticed before dictating.
    static var choicePath: String? {
        get { UserDefaults.standard.string(forKey: choiceKey + "Path") }
        set { UserDefaults.standard.set(newValue, forKey: choiceKey + "Path") }
    }
    /// The model to dictate with now: nil until one is chosen, or once the chosen one's folder is gone.
    static var usable: String? {
        guard let choice else { return nil }
        if choice != apple, let path = choicePath, !FileManager.default.fileExists(atPath: path) { return nil }
        return choice
    }
    private var engine: DictationEngine?
    /// Bumped at each start, so a late word from an earlier session never lands in a field.
    private var session = 0

    /// The text a field shows while dictating: what it held before, then what was said.
    nonisolated static func join(_ before: String, _ spoken: String) -> String {
        let spoken = spoken.trimmingCharacters(in: .whitespaces)
        guard !spoken.isEmpty else { return before }
        guard let last = before.last, !last.isWhitespace else { return before + spoken }
        return before + " " + spoken
    }

    /// Starts dictating into `text` for the field named `owner`, or stops if it is listening already. The first time,
    /// it shows the speech models to choose from instead.
    func toggle(_ owner: String, text: Binding<String>) {
        if listening == owner { finish(owner); return }
        guard let choice = Self.usable else { chooseModel(owner, text: text); return }
        start(owner, text: text, model: choice)
    }

    /// Shows the speech models to choose from at `owner`'s button; the one chosen then starts dictating there.
    func chooseModel(_ owner: String, text: Binding<String>) {
        if listening != nil, let listening { cancel(listening) }
        choosing = owner
        pending = (owner, text)
    }

    /// Makes `model` (kept at `path`, for a downloaded one) the one dictation uses and starts dictating into the
    /// field that asked, if its chooser is still open: a download can end long after it was closed.
    func choose(_ model: String, at path: String? = nil) {
        Self.choice = model
        Self.choicePath = path
        let asked = pending
        choosing = nil
        if let asked { start(asked.owner, text: asked.text, model: model) }
    }

    private func start(_ owner: String, text: Binding<String>, model: String) {
        engine?.cancel()
        engine = nil
        listening = owner
        starting = false
        session += 1
        let current = session
        let before = text.wrappedValue
        Task {
            do {
                try await Self.authorize(speech: model == Self.apple)
                guard self.session == current, self.listening == owner else { return }
                let engine: DictationEngine = model == Self.apple ? AppleDictation()
                    : ModelDictation(model) { starting in if self.session == current { self.starting = starting } }
                self.engine = engine
                // The one Dictation lives as long as the app, so these hold it strongly.
                try engine.start(heard: { spoken in
                    guard self.session == current else { return }
                    text.wrappedValue = Self.join(before, spoken)
                }, ended: { error in
                    guard self.session == current else { return }
                    self.listening = nil
                    self.starting = false
                    self.engine = nil
                    if let error { Self.show(error) }
                })
            } catch {
                guard self.session == current else { return }
                self.listening = nil
                self.starting = false
                self.engine = nil
                Self.show(error)
            }
        }
    }

    /// Stops listening for `owner`, keeping what was said. Before the microphone has started (macOS is still asking
    /// for it), nothing was said yet, and it doesn't start.
    func finish(_ owner: String) {
        guard listening == owner else { return }
        guard let engine else { cancel(owner); return }
        engine.finish()
    }

    /// Stops listening for `owner` and writes nothing more: the field was sent or cleared.
    func cancel(_ owner: String) {
        guard listening == owner else { return }
        session += 1
        engine?.cancel()
        engine = nil
        listening = nil
        starting = false
    }

    /// Asks for the microphone, and for Apple's speech recognition when it is the one used, the first time; throws if
    /// either was refused.
    private static func authorize(speech: Bool) async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw DictationError.microphoneDenied }
        default: throw DictationError.microphoneDenied
        }
        guard speech else { return }
        let status: SFSpeechRecognizerAuthorizationStatus = SFSpeechRecognizer.authorizationStatus() == .notDetermined
            ? await withCheckedContinuation { done in SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) } }
            : SFSpeechRecognizer.authorizationStatus()
        guard status == .authorized else { throw DictationError.speechDenied }
    }

    private static func show(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Dictation Didn’t Start"
        alert.informativeText = error.localizedDescription
        let settings = (error as? DictationError)?.settingsURL
        if settings != nil {
            alert.informativeText += " You can allow it in System Settings › Privacy & Security."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
        }
        if alert.runModal() == .alertFirstButtonReturn, let settings { NSWorkspace.shared.open(settings) }
    }
}

/// Apple's speech recognizer, in the Mac's language, kept on the device: nothing said leaves the Mac.
final class AppleDictation: DictationEngine {
    /// Whether the Mac can recognize its language on the device, without sending audio anywhere.
    static var available: Bool { SFSpeechRecognizer()?.supportsOnDeviceRecognition ?? false }

    private let audio = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapped = false
    private var done = false

    func start(heard: @escaping (String) -> Void, ended: @escaping (Error?) -> Void) throws {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { throw DictationError.unavailable }
        guard recognizer.supportsOnDeviceRecognition else { throw DictationError.notOnDevice }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.noMicrophone }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            VoiceLevel.shared.report(buffer)
        }
        tapped = true
        audio.prepare()
        do { try audio.start() } catch { stopAudio(); throw error }
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            DispatchQueue.main.async {
                guard let self, !self.done else { return }
                if let text { heard(text) }
                guard final || error != nil else { return }
                self.done = true
                self.stopAudio()
                // Ending with nothing more to hear, or hearing no speech at all (1110), is how a dictation ends,
                // not a failure; only another error while still listening is one.
                let quiet = final || self.request == nil || (error as NSError?)?.code == 1110
                ended(quiet ? nil : error)
            }
        }
    }

    func finish() {
        stopAudio()
        request?.endAudio()
        request = nil
    }

    func cancel() {
        done = true
        stopAudio()
        task?.cancel()
        request = nil
    }

    private func stopAudio() {
        if audio.isRunning { audio.stop() }
        if tapped { audio.inputNode.removeTap(onBus: 0); tapped = false }
    }
}

