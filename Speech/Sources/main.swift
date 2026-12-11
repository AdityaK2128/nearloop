// nearloop-speech: runs a downloaded speech model for Nearloop's mic button.
//
//   nearloop-speech catalog <folder>         the models this helper can run, as JSON: names, languages, download
//                                            size and popularity from Hugging Face; whether each is in <folder>
//   nearloop-speech download <id> <folder>   downloads one, printing progress as JSON lines
//   nearloop-speech listen <id> <folder>     loads one, reads 16 kHz mono Float32 audio on stdin (raw bytes) and
//                                            prints what was said so far as JSON lines; at the end of input, the
//                                            final text, then exits
//
// Every line printed is one JSON object: {"progress": 0.4}, {"ready": true}, {"text": "…", "final": false},
// {"error": "…"}.

import CoreML
import Foundation
import FluidAudio

// MARK: - Output

let output = FileHandle.standardOutput
let outputLock = NSLock()

func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    outputLock.lock()
    output.write(data + Data("\n".utf8))
    outputLock.unlock()
}

func fail(_ message: String) -> Never {
    emit(["error": message])
    exit(1)
}

// MARK: - The models

/// The Parakeet-family models FluidAudio's batch recognizer runs, by the names this helper takes. What each one
/// covers and how big it is come from Hugging Face, not from here.
let versions: [(id: String, version: AsrModelVersion)] = [
    ("v2", .v2), ("v3", .v3), ("ultra", .ultra), ("redux", .redux), ("phonon2", .phonon2), ("phonon25", .phonon25),
    ("bark3", .bark3), ("bark3Clean", .bark3Clean), ("tdtCtc110m", .tdtCtc110m), ("tdtJa", .tdtJa),
]

extension AsrModelVersion {
    /// FluidAudio's repository for this version (its own mapping, which it keeps internal).
    var repository: Repo {
        switch self {
        case .v2: .parakeetV2
        case .v3: .parakeetV3
        case .redux: .parakeetRedux
        case .ultra: .parakeetUltra
        case .phonon2: .phonon2
        case .phonon25: .phonon25
        case .bark3: .bark3
        case .bark3Clean: .bark3Clean
        case .tdtCtc110m: .parakeetTdtCtc110m
        case .tdtJa: .parakeetJa
        }
    }

    /// The files FluidAudio downloads for this version: its compiled models and vocabulary.
    var files: [String] {
        switch self {
        case .tdtJa: Array(ModelNames.TDTJa.requiredModels) + [ModelNames.TDTJa.vocabularyFile]
        case .v3, .redux, .ultra, .phonon2, .phonon25, .bark3, .bark3Clean:
            Array(ModelNames.ASR.requiredModelsV3()) + [ModelNames.ASR.vocabularyFile, "parakeet_v3_vocab.json"]
        case .tdtCtc110m: Array(ModelNames.ASR.requiredModelsFused) + [ModelNames.ASR.vocabularyFile]
        case .v2: Array(ModelNames.ASR.requiredModels) + [ModelNames.ASR.vocabularyFile]
        }
    }

    /// Versions whose compressed encoders use Core ML operations from macOS 15 on.
    var needsMacOS15: Bool {
        switch self {
        case .redux, .phonon2, .phonon25, .bark3, .bark3Clean: true
        default: false
        }
    }

    var runsHere: Bool {
        if #available(macOS 15, *) { return true }
        return !needsMacOS15
    }

    /// A readable name from the repository's: "parakeet-tdt-0.6b-v3-coreml" is "Parakeet TDT 0.6B v3".
    var displayName: String {
        let repo = repository
        let base = repo.subPath ?? String(repo.remotePath.split(separator: "/").last ?? "")
        let words = base.replacingOccurrences(of: "-coreml", with: "").split(separator: "-").map { word -> String in
            let lower = word.lowercased()
            if ["tdt", "ctc", "ane", "rnnt"].contains(lower) { return lower.uppercased() }
            if let last = lower.last, "bm".contains(last), lower.dropLast().allSatisfy({ $0.isNumber || $0 == "." }), lower.count > 1 {
                return lower.dropLast() + String(last).uppercased()
            }
            if lower.first == "v", lower.dropFirst().allSatisfy(\.isNumber) { return lower }
            if lower == "ja" { return "Japanese" }
            return lower.prefix(1).uppercased() + lower.dropFirst()
        }
        return words.joined(separator: " ")
    }
}

func version(named id: String) -> AsrModelVersion {
    guard let found = versions.first(where: { $0.id == id }) else { fail("Unknown speech model \(id).") }
    return found.version
}

/// Where a version lives in `folder`: its repository's folder, as FluidAudio lays it out.
func directory(_ version: AsrModelVersion, in folder: URL) -> URL {
    folder.appendingPathComponent(version.repository.folderName, isDirectory: true)
}

func installed(_ version: AsrModelVersion, in folder: URL) -> Bool {
    AsrModels.modelsExist(at: directory(version, in: folder), version: version)
}

// MARK: - Hugging Face

func json(_ url: String) async -> Any? {
    guard let url = URL(string: url) else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue("nearloop-speech", forHTTPHeaderField: "User-Agent")
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

/// Languages, popularity and download size of a version, from its Hugging Face repository.
func remoteFacts(_ version: AsrModelVersion) async -> [String: Any] {
    let repo = version.repository
    var facts: [String: Any] = [:]
    if let info = await json("https://huggingface.co/api/models/\(repo.remotePath)") as? [String: Any] {
        if let card = info["cardData"] as? [String: Any] {
            if let languages = card["language"] as? [String] { facts["languages"] = languages }
            else if let language = card["language"] as? String { facts["languages"] = [language] }
        }
        if let downloads = info["downloads"] as? Int { facts["downloads"] = downloads }
    }
    let sub = repo.subPath.map { "/" + $0 } ?? ""
    let tree = "https://huggingface.co/api/models/\(repo.remotePath)/tree/\(repo.revision)\(sub)?recursive=true"
    if let entries = await json(tree) as? [[String: Any]] {
        let prefix = repo.subPath.map { $0 + "/" } ?? ""
        let wanted = Set(version.files)
        let bytes = entries.reduce(0) { total, entry in
            guard entry["type"] as? String == "file", var path = entry["path"] as? String else { return total }
            if path.hasPrefix(prefix) { path.removeFirst(prefix.count) }
            let top = String(path.split(separator: "/").first ?? "")
            return wanted.contains(top) ? total + (entry["size"] as? Int ?? 0) : total
        }
        if bytes > 0 { facts["bytes"] = bytes }
    }
    return facts
}

func folderBytes(_ url: URL) -> Int {
    guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
    var total = 0
    for case let file as URL in walker {
        total += (try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
    }
    return total
}

// MARK: - Commands

func catalog(_ folder: URL) async {
    var rows: [[String: Any]] = []
    await withTaskGroup(of: (Int, [String: Any]).self) { group in
        for (index, entry) in versions.enumerated() {
            group.addTask {
                let version = entry.version
                var row = await remoteFacts(version)
                row["id"] = entry.id
                row["name"] = version.displayName
                row["repo"] = version.repository.remotePath + (version.repository.subPath.map { "/" + $0 } ?? "")
                row["path"] = directory(version, in: folder).path
                row["runsHere"] = version.runsHere
                if version.needsMacOS15 { row["needs"] = "macOS 15" }
                let present = installed(version, in: folder)
                row["installed"] = present
                if present { row["installedBytes"] = folderBytes(directory(version, in: folder)) }
                return (index, row)
            }
        }
        var ordered = Array(repeating: [String: Any](), count: versions.count)
        for await (index, row) in group { ordered[index] = row }
        rows = ordered
    }
    guard let data = try? JSONSerialization.data(withJSONObject: rows) else { fail("Couldn’t list the models.") }
    output.write(data + Data("\n".utf8))
}

func download(_ id: String, _ folder: URL) async {
    let version = version(named: id)
    guard version.runsHere else { fail("\(version.displayName) needs macOS 15 or later.") }
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // FluidAudio counts the files' download as the first half and compiling them as the second, which this
        // download doesn't report; the download is shown as the whole bar.
        _ = try await AsrModels.download(to: directory(version, in: folder), version: version) { progress in
            switch progress.phase {
            case .downloading: emit(["progress": min(0.99, progress.fractionCompleted * 2)])
            case .compiling: emit(["progress": 0.99])
            default: break
            }
        }
        emit(["done": true, "installedBytes": folderBytes(directory(version, in: folder))])
    } catch {
        fail(error.localizedDescription)
    }
}

/// Audio read from stdin, shared between the reader and the recognizer.
final class Heard: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var ended = false

    func append(_ more: [Float]) { lock.lock(); samples += more; lock.unlock() }
    func end() { lock.lock(); ended = true; lock.unlock() }
    var snapshot: (samples: [Float], ended: Bool) { lock.lock(); defer { lock.unlock() }; return (samples, ended) }
}

func listen(_ id: String, _ folder: URL) async {
    let version = version(named: id)
    let heard = Heard()
    // Audio arrives from the first moment, while the model loads; it is kept until there is something to hear it.
    Thread.detachNewThread {
        let input = FileHandle.standardInput
        var carry = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { heard.end(); return }
            carry += chunk
            let whole = carry.count / 4 * 4
            guard whole > 0 else { continue }
            let floats = carry.prefix(whole).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            carry.removeFirst(whole)
            heard.append(floats)
        }
    }
    let manager = AsrManager(config: .default)
    do {
        let models = try await AsrModels.load(from: directory(version, in: folder), version: version)
        try await manager.loadModels(models)
    } catch {
        fail("Couldn’t load \(version.displayName): \(error.localizedDescription)")
    }
    emit(["ready": true])

    // What was said is heard again, whole, as it grows: these models finish a minute of speech in well under a
    // second, so the latest words show while speaking, and the last pass, at the end, is the text kept.
    let sampleRate = 16_000
    var heardUpTo = 0
    var last = ""
    while true {
        let (samples, ended) = heard.snapshot
        let fresh = samples.count - heardUpTo
        if !ended && fresh < sampleRate * 6 / 10 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            continue
        }
        // Under a second of audio is too little to hear; at the end it is sent as nothing said.
        if samples.count < sampleRate {
            if ended { emit(["text": "", "final": true]); exit(0) }
            heardUpTo = samples.count
            continue
        }
        do {
            var state = TdtDecoderState.make(decoderLayers: version.decoderLayers)
            let result = try await manager.transcribe(samples, decoderState: &state)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            heardUpTo = samples.count
            if ended { emit(["text": text, "final": true]); exit(0) }
            if text != last { emit(["text": text, "final": false]); last = text }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Main

let arguments = CommandLine.arguments
guard arguments.count >= 3 else { fail("Usage: nearloop-speech catalog FOLDER | download ID FOLDER | listen ID FOLDER") }
switch arguments[1] {
case "catalog":
    await catalog(URL(fileURLWithPath: arguments[2], isDirectory: true))
case "download" where arguments.count >= 4:
    await download(arguments[2], URL(fileURLWithPath: arguments[3], isDirectory: true))
case "listen" where arguments.count >= 4:
    await listen(arguments[2], URL(fileURLWithPath: arguments[3], isDirectory: true))
default:
    fail("Usage: nearloop-speech catalog FOLDER | download ID FOLDER | listen ID FOLDER")
}
