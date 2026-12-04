import AppKit
import Foundation

/// Where the Splash models Nearloop downloads keep their files: the Hugging Face cache Splash's installer downloads
/// into (`HF_HUB_CACHE`), the default one or a folder chosen in Settings › Storage, such as on an external drive.
/// Splash's own records of its models stay in its data folder; only the large files move.
enum SplashStorage {
    static let key = "splashCache"

    /// The folder chosen in Settings, if any.
    static var custom: URL? {
        Prefs.defaults.string(forKey: key).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }

    /// The Hugging Face cache Splash uses without a chosen folder, as huggingface_hub finds it: HF_HUB_CACHE, else
    /// HF_HOME/hub, else XDG_CACHE_HOME/huggingface/hub, else ~/.cache/huggingface/hub.
    static var standard: URL {
        let env = ProcessInfo.processInfo.environment
        if let cache = env["HF_HUB_CACHE"], !cache.isEmpty { return URL(fileURLWithPath: (cache as NSString).expandingTildeInPath) }
        if let home = env["HF_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: (home as NSString).expandingTildeInPath).appendingPathComponent("hub")
        }
        let cache = env["XDG_CACHE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
        return cache.appendingPathComponent("huggingface/hub")
    }

    static var current: URL { custom ?? standard }

    /// Whether a folder is on a drive other than the startup disk, and how it is connected and formatted, for people.
    static func describe(_ folder: URL) -> (external: Bool, note: String?) {
        var probe = folder
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        let values = try? probe.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRootFileSystemKey, .volumeLocalizedFormatDescriptionKey])
        let external = values?.volumeIsRootFileSystem != true && values?.volumeIsInternal != true
        return (external, values?.volumeLocalizedFormatDescription)
    }

    static func freeBytes(_ folder: URL) -> Int64 {
        var probe = folder
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        // Some formats (ExFAT) report nothing free "for important usage"; the plain figure is right for them.
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
    }

    private static let probeLock = NSLock()
    private static var probed: [String: Bool] = [:]

    /// Whether macOS keeps files' extended attributes on this folder's drive in hidden "._NAME" files beside them,
    /// as it does on ExFAT and FAT drives. Splash would take those for snapshots and model parts, so `tidy` removes
    /// them there. Found by trying, once per folder.
    static func makesSidecarFiles(_ folder: URL) -> Bool {
        probeLock.lock(); defer { probeLock.unlock() }
        if let known = probed[folder.path] { return known }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = ".nearloop-probe-\(UUID().uuidString)"
        let probe = folder.appendingPathComponent(name), sidecar = folder.appendingPathComponent("._" + name)
        guard FileManager.default.createFile(atPath: probe.path, contents: Data()) else { return false }
        let value: [UInt8] = [1]
        _ = setxattr(probe.path, "com.nearloop.probe", value, value.count, 0, 0)
        let makes = FileManager.default.fileExists(atPath: sidecar.path)
        try? FileManager.default.removeItem(at: probe)
        try? FileManager.default.removeItem(at: sidecar)
        probed[folder.path] = makes
        return makes
    }

    /// Removes the hidden "._NAME" files macOS leaves in a Splash download folder on a drive that needs them
    /// (`makesSidecarFiles`); they hold only extended attributes. Nothing on other drives.
    static func tidy(_ folder: URL? = nil) {
        guard let folder = folder ?? custom, FileManager.default.fileExists(atPath: folder.path), makesSidecarFiles(folder) else { return }
        let all = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        for url in all where url.lastPathComponent.hasPrefix("._") { try? FileManager.default.removeItem(at: url) }
    }

    /// Deletes a blob of a Hugging Face cache. Some tools keep the blobs of every repository in one shared folder
    /// of the cache and leave a link in the repository's blobs; then the file the link names goes too, once
    /// nothing else names it: no other link in the cache, and no entry still there in the "NAME.refs" list such a
    /// store keeps beside it. Nothing outside the cache is touched.
    nonisolated static func release(_ blob: URL, in root: URL) {
        let fm = FileManager.default
        let named = try? fm.destinationOfSymbolicLink(atPath: blob.path)
        try? fm.removeItem(at: blob)
        guard let named else { return }
        let shared = URL(fileURLWithPath: named, relativeTo: blob.deletingLastPathComponent()).standardizedFileURL
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard shared.path.hasPrefix(base), fm.fileExists(atPath: shared.path) else { return }
        for case let url as URL in fm.enumerator(at: root, includingPropertiesForKeys: nil) ?? FileManager.DirectoryEnumerator() {
            guard let other = try? fm.destinationOfSymbolicLink(atPath: url.path) else { continue }
            if URL(fileURLWithPath: other, relativeTo: url.deletingLastPathComponent()).standardizedFileURL == shared { return }
        }
        let refs = shared.appendingPathExtension("refs")
        if let list = try? String(contentsOf: refs, encoding: .utf8) {
            for entry in list.split(whereSeparator: \.isNewline) where !entry.trimmingCharacters(in: .whitespaces).isEmpty {
                let other = entry.hasPrefix("/") ? String(entry) : base + entry
                if (try? fm.attributesOfItem(atPath: other)) != nil { return }
            }
        }
        for url in [shared, refs, shared.appendingPathExtension("lock")] { try? fm.removeItem(at: url) }
    }

    /// A file of an installed Splash model in some Hugging Face cache: the cache, and its place in it
    /// (models--OWNER--REPO/snapshots/COMMIT/NAME).
    struct CachedFile: Hashable {
        let root: URL
        let path: String
        let bytes: Int64
        var url: URL { root.appendingPathComponent(path) }
        var repository: URL { root.appendingPathComponent(String(path.split(separator: "/").first ?? "")) }
    }

    struct Installation {
        let model: String
        var files: [CachedFile] = []
    }

    /// The installed Splash models with files in a Hugging Face cache other than `destination`, read from the records
    /// Splash writes (model.json), wherever their files are: the default cache, a folder chosen before, or one
    /// chosen while files stayed where they were. Only complete ones: a model missing files needs downloading.
    static func installations(outside destination: URL) -> [Installation] {
        let fm = FileManager.default
        let library = URL(fileURLWithPath: Splash.library)
        let excluded = destination.resolvingSymlinksInPath().standardizedFileURL.path
        var found: [Installation] = []
        for owner in (try? fm.contentsOfDirectory(atPath: library.path)) ?? [] where !owner.hasPrefix(".") {
            for entry in (try? fm.contentsOfDirectory(atPath: library.appendingPathComponent(owner).path)) ?? [] where !entry.hasPrefix(".") {
                let record = library.appendingPathComponent(owner).appendingPathComponent(entry).appendingPathComponent("model.json")
                guard let data = try? Data(contentsOf: record),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let model = object["model"] as? String,
                      let files = object["files"] as? [String: [String: Any]] else { continue }
                let paths = files.values.compactMap { $0["path"] as? String }
                guard paths.count == files.count, paths.allSatisfy({ fm.fileExists(atPath: $0) }) else { continue }
                var installation = Installation(model: model)
                for file in files.values {
                    guard let path = file["path"] as? String else { continue }
                    let folder = URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
                    let parts = folder.pathComponents + [URL(fileURLWithPath: path).lastPathComponent]
                    // …/<cache>/models--OWNER--REPO/snapshots/<commit>/<name>
                    guard let index = parts.lastIndex(where: { $0.hasPrefix("models--") }), index + 2 < parts.count,
                          parts[index + 1] == "snapshots" else { continue }
                    let root = URL(fileURLWithPath: NSString.path(withComponents: Array(parts[..<index])))
                    guard root.path != excluded else { continue }
                    installation.files.append(CachedFile(root: root, path: parts[index...].joined(separator: "/"),
                                                         bytes: Int64((file["bytes"] as? Int) ?? 0)))
                }
                if !installation.files.isEmpty { found.append(installation) }
            }
        }
        return found
    }
}

/// Moves the files of the installed Splash models from one Hugging Face cache to another, safely: copies them,
/// sets the originals aside, has Splash's own installer link each model to the copies (offline, so nothing is
/// downloaded), and deletes the originals only once every model is linked. On a failure the originals go back.
@MainActor
final class SplashMover: ObservableObject {
    enum State: Equatable {
        case idle
        case copying(done: Int64, total: Int64)
        case linking(String)
        case failed(String)
        case finished(String)
    }

    static let shared = SplashMover()
    @Published private(set) var state = State.idle
    var busy: Bool { if case .copying = state { return true }; if case .linking = state { return true }; return false }
    private var cancelled = false

    /// What moving to `destination` (nil: the default cache) would move: the models and their bytes.
    func plan(_ destination: URL?) -> (models: [String], bytes: Int64) {
        let installations = SplashStorage.installations(outside: destination ?? SplashStorage.standard)
        return (installations.map(\.model), Set(installations.flatMap(\.files)).reduce(0) { $0 + $1.bytes })
    }

    /// Why a move can't start now, or nil.
    func blocker() -> String? {
        let server = ServerController.shared
        if server.engine == .splash && server.owned { return "Stop the Splash model first: its files can’t move while it runs." }
        if SplashDownloads.shared.jobs.values.contains(where: \.busy) { return "Wait for the Splash downloads to finish, or pause them." }
        if Splash.runtime ?? Splash.findRuntime() == nil { return "Splash isn’t installed on this Mac." }
        return nil
    }

    func cancel() { cancelled = true }

    /// Makes `destination` (nil: the default cache) where Splash's downloads go, moving the installed models' files
    /// there when `moveFiles`.
    func use(_ destination: URL?, moveFiles: Bool) async {
        let target = (destination ?? SplashStorage.standard).resolvingSymlinksInPath()
        let previous = Prefs.defaults.string(forKey: SplashStorage.key) ?? ""
        guard moveFiles else {
            Prefs.defaults.set(destination?.path ?? "", forKey: SplashStorage.key)
            state = .finished("New Splash downloads go to \(Self.short(target)).")
            return
        }
        if let blocker = blocker() { state = .failed(blocker); return }
        guard let runtime = Splash.runtime ?? Splash.findRuntime() else { return }
        cancelled = false
        let installations = SplashStorage.installations(outside: target)
        let files = Array(Set(installations.flatMap(\.files))).sorted { $0.url.path < $1.url.path }
        let total = files.reduce(0) { $0 + $1.bytes }
        let free = SplashStorage.freeBytes(target)
        guard total + 1_000_000_000 < free else {
            state = .failed(String(format: "%@ has %.1f GB free; the models need %.1f GB.", Self.short(target), Double(free) / 1e9, Double(total) / 1e9))
            return
        }
        // 1. Copy, as plain files, so any drive's format holds them (ExFAT has no links). Each repository's refs
        //    come too: they say which commit a branch is at, which an offline install needs.
        state = .copying(done: 0, total: total)
        let mover = self
        let copied = await Task.detached { () -> String? in
            await Self.copy(files, to: target, total: total) { done in
                Task { @MainActor in if mover.busy { mover.state = .copying(done: done, total: total) } }
            } cancelled: { await MainActor.run { mover.cancelled } }
        }.value
        if let problem = copied { state = .failed(problem); return }
        await Task.detached { SplashStorage.tidy(target) }.value
        // 2. Set the originals aside, so Splash finds its records' files gone and links each model to the copies.
        var setAside: [URL] = []
        for file in files {
            do {
                try FileManager.default.moveItem(at: file.url, to: file.url.appendingPathExtension("nearloop-moving"))
                setAside.append(file.url)
            } catch {
                restore(setAside)
                state = .failed("Couldn’t set \(file.url.lastPathComponent) aside: \(error.localizedDescription)")
                return
            }
        }
        Prefs.defaults.set(destination?.path ?? "", forKey: SplashStorage.key)
        for installation in installations {
            state = .linking(installation.model)
            if let problem = await relink(installation.model, runtime: runtime) {
                // The originals go back, and so does the setting. Models already linked to the copies stay so: both
                // sets of files are there.
                restore(setAside)
                Prefs.defaults.set(previous, forKey: SplashStorage.key)
                state = .failed("Splash couldn’t use the moved files of \(installation.model): \(problem). The original files were put back.")
                await AppStore.shared.scan()
                return
            }
        }
        await Task.detached { SplashStorage.tidy(target) }.value
        // 3. Every model runs from the copies: delete the originals, and each blob a link of them named that no
        //    other link in its repository still names (another revision of the same file).
        let fm = FileManager.default
        var blobs: [URL: URL] = [:]
        for url in setAside {
            let moved = url.appendingPathExtension("nearloop-moving")
            if let blob = try? fm.destinationOfSymbolicLink(atPath: moved.path) {
                blobs[moved] = URL(fileURLWithPath: blob, relativeTo: moved.deletingLastPathComponent()).standardizedFileURL
            }
        }
        var stillNamed = Set<String>()
        for repository in Set(files.map(\.repository)) {
            let snapshots = repository.appendingPathComponent("snapshots")
            for link in (fm.enumerator(at: snapshots, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
            where link.pathExtension != "nearloop-moving" {
                if let blob = try? fm.destinationOfSymbolicLink(atPath: link.path) {
                    stillNamed.insert(URL(fileURLWithPath: blob, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path)
                }
            }
        }
        let released = setAside.compactMap { url -> (URL, URL)? in
            let moved = url.appendingPathExtension("nearloop-moving")
            try? fm.removeItem(at: moved)
            guard let blob = blobs[moved], !stillNamed.contains(blob.path) else { return nil }
            return (blob, files.first { $0.url == url }?.root ?? blob.deletingLastPathComponent())
        }
        await Task.detached { for (blob, root) in released { SplashStorage.release(blob, in: root) } }.value
        await AppStore.shared.scan()
        state = .finished(String(format: "Moved %d model%@ (%.1f GB) to %@.", installations.count, installations.count == 1 ? "" : "s",
                                 Double(total) / 1e9, Self.short(target)))
    }

    private func restore(_ urls: [URL]) {
        for url in urls { try? FileManager.default.moveItem(at: url.appendingPathExtension("nearloop-moving"), to: url) }
    }

    /// Splash's installer, offline, for one model: it finds the record's files gone, and installs the model again
    /// from the files in the cache Splash now uses. Nil when it did; else why not.
    private func relink(_ model: String, runtime: Splash.Runtime) async -> String? {
        let process = Process()
        process.executableURL = runtime.python
        process.arguments = ["-u", runtime.root.appendingPathComponent("install/models.py").path, "--models", Splash.library,
                             "--model", model, "prepare"]
        var environment = Splash.environment()
        environment["PYTHONPATH"] = runtime.root.path
        environment["HF_HUB_OFFLINE"] = "1"
        process.environment = environment
        process.currentDirectoryURL = runtime.root
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let output: String = await withCheckedContinuation { continuation in
            process.terminationHandler = { _ in
                continuation.resume(returning: String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
            do { try process.run() } catch { continuation.resume(returning: "error: \(error.localizedDescription)") }
        }
        guard process.terminationStatus != 0 else { return nil }
        let lines = output.split(separator: "\n").map(String.init)
        return lines.last { $0.hasPrefix("error:") }.map { String($0.dropFirst(7)) } ?? lines.last ?? "code \(process.terminationStatus)"
    }

    /// Copies each file (following its link to the blob) to the same place under `target`, 8 MB at a time, and each
    /// of their repositories' refs. A copy already there with the same size is kept. Nil when done; else why not.
    nonisolated private static func copy(_ files: [SplashStorage.CachedFile], to target: URL, total: Int64,
                                         progress: @escaping (Int64) -> Void,
                                         cancelled: @escaping () async -> Bool) async -> String? {
        let fm = FileManager.default
        var done: Int64 = 0
        for file in files {
            if await cancelled() { return "Stopped. The files are where they were." }
            let from = file.url.resolvingSymlinksInPath()
            let to = target.appendingPathComponent(file.path)
            let size = (try? from.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            if let existing = try? to.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(existing) == size {
                done += size
                progress(done)
                continue
            }
            do {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                let partial = to.appendingPathExtension("part")
                try? fm.removeItem(at: partial)
                guard fm.createFile(atPath: partial.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let reader = try FileHandle(forReadingFrom: from), writer = try FileHandle(forWritingTo: partial)
                defer { try? reader.close(); try? writer.close() }
                while true {
                    let chunk = try autoreleasepool { try reader.read(upToCount: 8 << 20) } ?? Data()
                    if chunk.isEmpty { break }
                    try writer.write(contentsOf: chunk)
                    done += Int64(chunk.count)
                    if done % (256 << 20) < Int64(chunk.count) { progress(done) }
                    if await cancelled() { try? fm.removeItem(at: partial); return "Stopped. The files are where they were." }
                }
                try writer.synchronize()
                try fm.moveItem(at: partial, to: to)
            } catch {
                return "Couldn’t copy \(from.lastPathComponent): \(error.localizedDescription)"
            }
        }
        for repository in Set(files.map(\.repository)) {
            let refs = repository.appendingPathComponent("refs")
            let base = repository.deletingLastPathComponent().path
            for url in (fm.enumerator(at: refs, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL]) ?? []
            where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                let to = target.appendingPathComponent(String(url.path.dropFirst(base.count + 1)))
                try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = try? Data(contentsOf: url) { try? data.write(to: to) }
            }
        }
        return nil
    }

    static func short(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }
}
