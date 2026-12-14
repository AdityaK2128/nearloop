// nearloop-speech: runs a downloaded speech model for Nearloop's mic button.
//
//   nearloop-speech catalog <folder>         the models this helper can run, as JSON: names, languages, download
//                                            size and popularity from Hugging Face; whether each is in <folder>
//   nearloop-speech download <id> <folder>   downloads one, printing progress as JSON lines
//   nearloop-speech listen <id> <folder>     loads one and hears dictations, one after another, in frames of
//                                            16 kHz mono Float32 audio on stdin (see Heard); prints what was said
//                                            so far as JSON lines, and each dictation's final text; it stays up
//                                            for the next until the input closes
//
// What each prints, one JSON value per line:
//   catalog    one array: a row per model (id, name, repo, path, runsHere, installed, installedBytes, languages, …)
//   download   {"progress": 0.4} as it goes, then {"done": true, "installedBytes": 123}
//   listen     {"ready": true} once loaded, then for each dictation n (from 0) {"text": "…", "final": false, "n": 0}
//              as it is heard and {"text": "…", "final": true, "n": 0} at its end
// A failure prints {"error": "…"} and exits with status 1.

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

    /// Pieces from other repositories that FluidAudio looks for in this version's folder when it loads, and that it
    /// otherwise downloads at that moment, with the whole of their repository. The 110M model's CTC head (1 MB) is
    /// one: missing, the first dictation would fetch 100 MB more, outside the model's folder. Fetched with the
    /// model, each is counted in its size, there offline, and removed with it.
    var extras: [(repo: Repo, path: String)] {
        switch self {
        case .tdtCtc110m: [(.parakeetCtc110m, ModelNames.ASR.ctcHeadFile)]
        default: []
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
    let dir = directory(version, in: folder)
    return AsrModels.modelsExist(at: dir, version: version)
        && version.extras.allSatisfy { complete(dir.appendingPathComponent($0.path)) }
}

/// Whether a compiled model bundle is whole: compiled, and with no file still partly downloaded.
func complete(_ bundle: URL) -> Bool {
    let files = FileManager.default.enumerator(atPath: bundle.path)?.compactMap { $0 as? String } ?? []
    return files.contains("coremldata.bin") && !files.contains { $0.hasSuffix(".partial") }
}

// MARK: - Hugging Face

func json(_ url: String) async -> Any? {
    guard let url = URL(string: url) else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 8)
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
        if bytes > 0 {
            var extraBytes = 0
            for extra in version.extras {
                let url = "https://huggingface.co/api/models/\(extra.repo.remotePath)/tree/\(extra.repo.revision)/\(extra.path)?recursive=true"
                let entries = await json(url) as? [[String: Any]] ?? []
                extraBytes += entries.reduce(0) { $0 + ($1["type"] as? String == "file" ? $1["size"] as? Int ?? 0 : 0) }
            }
            facts["bytes"] = bytes + extraBytes
        }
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
        // The extras go into the model's own folder, where FluidAudio looks first.
        for extra in version.extras where !complete(directory(version, in: folder).appendingPathComponent(extra.path)) {
            try await ModelHub.download(extra.repo, subdirectory: extra.path, to: directory(version, in: folder))
        }
        emit(["done": true, "installedBytes": folderBytes(directory(version, in: folder))])
    } catch {
        fail(error.localizedDescription)
    }
}

/// The dictations read from stdin, shared between the reader and the recognizer. The input is a series of frames:
/// a little-endian UInt32 byte count, then that many bytes of 16 kHz mono Float32 audio. A count of 0 ends the
/// dictation under way (its final text is written), 0xFFFFFFFF drops it (nothing more is written for it); the end of
/// the input ends the one under way and then the helper.
final class Heard: @unchecked Sendable {
    struct Dictation { var samples: [Float] = []; var ended = false; var dropped = false }
    private let lock = NSLock()
    private var dictations: [Dictation] = [Dictation()]
    private(set) var closed = false

    func append(_ more: [Float]) { lock.lock(); dictations[dictations.count - 1].samples += more; lock.unlock() }
    func end(dropping: Bool) {
        lock.lock()
        dictations[dictations.count - 1].ended = true
        dictations[dictations.count - 1].dropped = dropping
        dictations.append(Dictation())
        lock.unlock()
    }
    func close() { lock.lock(); closed = true; lock.unlock() }

    /// Dictation `index` as it stands, and whether the input has closed.
    func snapshot(_ index: Int) -> (Dictation, closed: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (index < dictations.count ? dictations[index] : Dictation(), closed)
    }
    /// Lets go of a finished dictation's audio.
    func release(_ index: Int) { lock.lock(); if index < dictations.count { dictations[index].samples = [] }; lock.unlock() }
}

/// Reads the frames on stdin into `heard`, until the input closes.
func readFrames(into heard: Heard) {
    let input = FileHandle.standardInput
    var pending = Data()
    var need: Int?  // bytes of audio the current frame still has to bring
    while true {
        let chunk = input.availableData
        if chunk.isEmpty { heard.close(); return }
        pending += chunk
        while true {
            if need == nil {
                guard pending.count >= 4 else { break }
                let count = pending.prefix(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
                pending.removeFirst(4)
                if count == 0 { heard.end(dropping: false); continue }
                if count == UInt32.max { heard.end(dropping: true); continue }
                need = Int(count)
            }
            guard let wanted = need, pending.count >= wanted else { break }
            let whole = wanted / 4 * 4
            let floats = pending.prefix(whole).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            pending.removeFirst(wanted)
            need = nil
            heard.append(floats)
        }
    }
}

func listen(_ id: String, _ folder: URL) async {
    let version = version(named: id)
    let heard = Heard()
    // Audio arrives from the first moment, while the model loads; it is kept until there is something to hear it.
    Thread.detachNewThread { readFrames(into: heard) }
    let manager = AsrManager(config: .default)
    do {
        let models = try await AsrModels.load(from: directory(version, in: folder), version: version)
        try await manager.loadModels(models)
    } catch {
        fail("Couldn’t load \(version.displayName): \(error.localizedDescription)")
    }
    emit(["ready": true])

    // What was said is heard again as it grows: these models finish a minute of speech in well under a second, so
    // the latest words show while speaking. Once the unsettled part passes `settleAfter`, it is cut at its quietest
    // moment (a pause between words) and the text before the cut is kept; only what follows is heard again, so a
    // long dictation costs no more per pass than a short one. At the end, the whole recording is heard once more.
    // Each dictation is numbered ("n", from 0) so the app can tell a late line of an earlier one from its own.
    let rate = 16_000
    let settleAfter = rate * 12
    let wholeUpTo = rate * 60 * 10
    func hear(_ samples: ArraySlice<Float>) async throws -> String {
        // A word or two ("Yes.") can take under a second, which the model doesn't hear: it gets a second, padded with
        // silence. A fifth of a second is too short to hold a word.
        guard samples.count >= rate / 5 else { return "" }
        var audio = Array(samples)
        if audio.count < rate { audio += [Float](repeating: 0, count: rate - audio.count) }
        var state = TdtDecoderState.make(decoderLayers: version.decoderLayers)
        let result = try await manager.transcribe(audio, decoderState: &state)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var index = 0
    while true {
        var settledText = "", settledAt = 0, heardUpTo = 0, last = ""
        while true {
            let (dictation, closed) = heard.snapshot(index)
            let samples = dictation.samples
            if dictation.dropped { break }
            // The input closing ends the dictation under way: its text is final, and then there is no more.
            let ended = dictation.ended || closed
            if !ended && samples.count - heardUpTo < rate * 6 / 10 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                continue
            }
            do {
                if ended {
                    // The whole recording, heard once more in one pass (seconds for many minutes of speech), is the
                    // most accurate text; past `wholeUpTo`, the settled pieces stand.
                    let text = samples.count <= wholeUpTo ? try await hear(samples[...])
                        : joined(settledText, try await hear(samples[settledAt...]))
                    if !(closed && !dictation.ended && samples.isEmpty) {
                        emit(["text": text, "final": true, "n": index])
                    }
                    if closed && !dictation.ended { exit(0) }
                    break
                }
                if samples.count - settledAt > settleAfter {
                    let cut = quietest(samples, from: settledAt + rate * 5, to: samples.count - rate * 3)
                    settledText = joined(settledText, try await hear(samples[settledAt..<cut]))
                    settledAt = cut
                }
                let text = joined(settledText, try await hear(samples[settledAt...]))
                heardUpTo = samples.count
                if text != last { emit(["text": text, "final": false, "n": index]); last = text }
            } catch {
                fail(error.localizedDescription)
            }
        }
        heard.release(index)
        index += 1
    }
}

/// The middle of the quietest quarter second between `from` and `to`: where a cut falls between words.
func quietest(_ samples: [Float], from: Int, to: Int) -> Int {
    let frame = 320, window = 12  // 20 ms frames, a 240 ms window
    guard to - from > frame * window else { return max(from, min(to, (from + to) / 2)) }
    var energies: [Float] = []
    var i = from
    while i + frame <= to {
        var sum: Float = 0
        for j in i..<(i + frame) { sum += samples[j] * samples[j] }
        energies.append(sum)
        i += frame
    }
    var running = energies.prefix(window).reduce(0, +)
    var best = running, bestStart = 0
    for k in window..<energies.count {
        running += energies[k] - energies[k - window]
        if running < best { best = running; bestStart = k - window + 1 }
    }
    return from + (bestStart + window / 2) * frame
}

func joined(_ a: String, _ b: String) -> String {
    a.isEmpty ? b : b.isEmpty ? a : a + " " + b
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
