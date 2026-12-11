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
    case microphoneDenied, speechDenied, unavailable, notOnDevice, noMicrophone

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Nearloop isn’t allowed to use the microphone."
        case .speechDenied: "Nearloop isn’t allowed to use speech recognition."
        case .unavailable: "Speech recognition isn’t available for your language right now."
        case .notOnDevice: "This Mac can’t recognize speech in your language on the device, and Nearloop doesn’t send your voice online."
        case .noMicrophone: "No microphone was found."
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

    /// Starts dictating into `text` for the field named `owner`, or stops if it is listening already.
    func toggle(_ owner: String, text: Binding<String>) {
        if listening == owner { finish(owner); return }
        engine?.cancel()
        engine = nil
        listening = owner
        session += 1
        let current = session
        let before = text.wrappedValue
        Task {
            do {
                try await Self.authorize()
                guard self.session == current, self.listening == owner else { return }
                let engine = AppleDictation()
                self.engine = engine
                // The one Dictation lives as long as the app, so these hold it strongly.
                try engine.start(heard: { spoken in
                    guard self.session == current else { return }
                    text.wrappedValue = Self.join(before, spoken)
                }, ended: { error in
                    guard self.session == current else { return }
                    self.listening = nil
                    self.engine = nil
                    if let error { Self.show(error) }
                })
            } catch {
                guard self.session == current else { return }
                self.listening = nil
                self.engine = nil
                Self.show(error)
            }
        }
    }

    /// Stops listening for `owner`, keeping what was said.
    func finish(_ owner: String) {
        guard listening == owner else { return }
        engine?.finish()
    }

    /// Stops listening for `owner` and writes nothing more: the field was sent or cleared.
    func cancel(_ owner: String) {
        guard listening == owner else { return }
        session += 1
        engine?.cancel()
        engine = nil
        listening = nil
    }

    /// Asks for the microphone and for speech recognition the first time; throws if either was refused.
    private static func authorize() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw DictationError.microphoneDenied }
        default: throw DictationError.microphoneDenied
        }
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
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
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

/// The mic button beside a text field: click to dictate into it, click again to stop.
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
        .help(on ? "Stop Dictation" : "Dictate (recognized on this Mac)")
    }
}
