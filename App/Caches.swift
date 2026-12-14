import Foundation

/// What Nearloop and its engines leave on disk that can go without losing anything you made: the prompt caches agents'
/// conversations build on the SSD, the engines' logs and temporary files. Chats, models and settings are never touched.
///
/// Kept in check by itself, at launch and at every model load (`maintain`): a prompt cache for a model that is no
/// longer on this Mac goes, every prompt cache goes when the cache is turned off, the oldest models' caches go while
/// together, Kapitsa's and Splash's alike, they are over the size chosen in Settings › Storage (the model about to load
/// keeps its own, and its engine keeps that within the size), logs over 20 MB keep their last 2 MB, and Nearloop's
/// temporary files go after a day. Settings › Storage shows the sizes and clears them on demand (`clear`).
enum Caches {
    enum Kind: String, CaseIterable, Identifiable {
        case promptCache, splashCache, offloadCache, logs, temporary
        var id: String { rawValue }

        var title: String {
            switch self {
            case .promptCache: return "Prompt Cache"
            case .splashCache: return "Splash Prompt Cache"
            case .offloadCache: return "iPhone Offload Cache"
            case .logs: return "Engine Logs"
            case .temporary: return "Temporary Files"
            }
        }

        var detail: String {
            switch self {
            case .promptCache: return "Agents’ and apps’ conversations, kept so a long prompt isn’t read again after a reload."
            case .splashCache: return "The same, for models loaded with Splash, which keeps it across restarts. The Splash app shares it."
            case .offloadCache: return "The same, for iPhone Offload."
            case .logs: return "What the engines printed while serving."
            case .temporary: return "Files left from attachments, downloads and updates."
            }
        }

        /// Whether the loaded model uses it, so clearing waits until no model is loaded.
        var inUseWhileServing: Bool { self != .temporary }
    }

    struct Folders {
        var promptCache: URL
        /// Splash's own prompt cache (its default `--cache-dir`): one folder per model and settings, named by a hash,
        /// with a lock file Splash holds while it serves from it, as Kapitsa does.
        var splashCache: URL
        var offloadCache: URL
        var logs: [URL]
        var temporary: [URL]
        /// Where Nearloop's own temporary items are, named "nearloop-…".
        var systemTemporary: URL

        static var current: Folders {
            #if NEARLOOP_TESTS
            // The tests never touch this Mac's caches: theirs live in the run's own folder.
            let home = AppPaths.support.appendingPathComponent("kapitsa-home")
            let splash = AppPaths.support.appendingPathComponent("splash-cache")
            #else
            let home = Kapitsa.home
            let splash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Splash/prefix-cache")
            #endif
            return Folders(promptCache: home.appendingPathComponent("prefix-cache"), splashCache: splash,
                           offloadCache: AppPaths.support.appendingPathComponent("offload/omlx-home/cache"),
                           logs: [AppPaths.support.appendingPathComponent("logs"), home.appendingPathComponent("logs"),
                                  AppPaths.support.appendingPathComponent("offload/engine.log")],
                           temporary: [home.appendingPathComponent("tmp")],
                           systemTemporary: Caches.systemTemporary)
        }
    }

    #if NEARLOOP_TESTS
    static var systemTemporary: URL { AppPaths.support.appendingPathComponent("tmp") }
    #else
    static var systemTemporary: URL { FileManager.default.temporaryDirectory }
    #endif

    /// Whether a cache's model is still on this Mac. A model on a drive that isn't connected now, or behind a link
    /// whose target isn't reachable, counts as present: its cache waits for the drive.
    static func modelPresent(_ path: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) || (try? fm.destinationOfSymbolicLink(atPath: path)) != nil { return true }
        let parts = URL(fileURLWithPath: path).pathComponents
        if parts.count > 2, parts[1] == "Volumes", !fm.fileExists(atPath: "/Volumes/" + parts[2]) { return true }
        return false
    }

    static let logLimit: Int64 = 20 << 20
    static let logKeep: Int64 = 2 << 20
    static let temporaryAge: TimeInterval = 24 * 3600

    // MARK: Sizes

    static func sizes(_ folders: Folders = .current) -> [Kind: Int64] {
        var out: [Kind: Int64] = [:]
        out[.promptCache] = size(of: folders.promptCache)
        out[.splashCache] = size(of: folders.splashCache)
        out[.offloadCache] = size(of: folders.offloadCache)
        out[.logs] = folders.logs.reduce(0) { $0 + size(of: $1) }
        out[.temporary] = folders.temporary.reduce(0) { $0 + size(of: $1) } + ownTemporary(in: folders.systemTemporary).reduce(0) { $0 + size(of: $1) }
        return out
    }

    /// Bytes on disk under a file or folder; links aren't followed.
    static func size(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else { return 0 }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
        func bytes(_ item: URL) -> Int64 {
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return 0 }
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        guard isFolder.boolValue else { return bytes(url) }
        var total: Int64 = 0
        if let walker = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: []) {
            for case let item as URL in walker { total += bytes(item) }
        }
        return total
    }

    /// Nearloop's own items in the system's temporary folder: "nearloop-…" (never another app's).
    static func ownTemporary(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("nearloop-") && !$0.lastPathComponent.hasPrefix("nearloop-tests-") }
    }

    // MARK: Prompt cache limit

    /// The prompt cache's size limit from its setting ("2G", "512M"); nil for "auto" (the engine's own) and 0 for off.
    static func limitBytes(_ setting: String) -> Int64? {
        let text = setting.trimmingCharacters(in: .whitespaces).uppercased()
        if text == "0" { return 0 }
        guard let unit = text.last, let number = Double(text.dropLast()), number > 0 else { return nil }
        switch unit {
        case "G": return Int64(number * 1_073_741_824)
        case "M": return Int64(number * 1_048_576)
        default: return nil
        }
    }

    /// One model's prompt cache: Kapitsa keeps one folder per model, whose about.txt names the model's folder.
    struct ModelCache {
        let folder: URL
        let model: String?
        let bytes: Int64
        let lastUsed: Date
        /// Whether an engine has it open now (holds its lock file).
        var inUse = false
    }

    static func modelCaches(in root: URL) -> [ModelCache] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).compactMap { folder in
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
            let about = (try? String(contentsOf: folder.appendingPathComponent("about.txt"), encoding: .utf8)) ?? ""
            let model = about.split(separator: "\n").first { $0.hasPrefix("model: ") }.map { String($0.dropFirst(7)) }
            return ModelCache(folder: folder, model: model, bytes: size(of: folder), lastUsed: lastUsed(folder),
                              inUse: locked(folder.appendingPathComponent("lock")))
        }
    }

    /// When a cache was last used: its lock file's date, which Kapitsa sets at open and hourly while open;
    /// else its newest file or folder.
    static func lastUsed(_ folder: URL) -> Date {
        if let date = (try? folder.appendingPathComponent("lock").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            return date
        }
        var newest = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let item as URL in walker {
                if let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, date > newest { newest = date }
            }
        }
        return newest
    }

    /// Whether a process holds the lock file (flock), as Kapitsa does while it serves from that cache.
    static func locked(_ file: URL) -> Bool {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }

    /// Splash's prompt cache folders, each with the model Nearloop saw Splash hold it for (`Prefs.splashCacheFolders`):
    /// Splash names them by a hash.
    static func splashCaches(in root: URL) -> [ModelCache] {
        var owners: [String: String] = [:]
        for (model, folder) in Prefs.splashCacheFolders { owners[folder] = model }
        return modelCaches(in: root).map {
            ModelCache(folder: $0.folder, model: owners[$0.folder.lastPathComponent], bytes: $0.bytes, lastUsed: $0.lastUsed, inUse: $0.inUse)
        }
    }

    /// The Splash cache folder a Splash serving now holds (its lock file); with two held (the Splash app serving too),
    /// the one opened last.
    static func heldFolder(in root: URL) -> String? {
        children(root).filter { locked($0.appendingPathComponent("lock")) }.max { lastUsed($0) < lastUsed($1) }?.lastPathComponent
    }

    /// The model caches to delete: every one when the cache is off; ones whose model is gone; then, oldest first,
    /// while the rest are over `limit`. The model about to load (`keeping`) stays: its engine keeps it within the limit.
    static func excess(_ caches: [ModelCache], limit: Int64?, keeping: String?, exists: (String) -> Bool) -> [ModelCache] {
        let caches = caches.filter { !$0.inUse }
        if limit == 0 { return caches }
        let resolvedKeep = keeping.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        func kept(_ cache: ModelCache) -> Bool {
            guard let model = cache.model, let resolvedKeep else { return false }
            return model == keeping || URL(fileURLWithPath: model).resolvingSymlinksInPath().path == resolvedKeep
        }
        var doomed = caches.filter { cache in
            guard let model = cache.model else { return false }
            return !kept(cache) && !exists(model)
        }
        guard let limit else { return doomed }
        var rest = caches.filter { cache in !doomed.contains { $0.folder == cache.folder } }
        var total = rest.reduce(0) { $0 + $1.bytes }
        rest.sort { $0.lastUsed < $1.lastUsed }
        for cache in rest where total > limit && !kept(cache) {
            doomed.append(cache)
            total -= cache.bytes
        }
        return doomed
    }

    // MARK: Upkeep

    /// At launch and at every model load: trims the prompt cache to its setting, long logs to their end, and old
    /// temporary files. `keeping` is the model about to load. Returns the bytes freed.
    @discardableResult
    static func maintain(_ folders: Folders = .current, setting: String = Prefs.diskCache, keeping: String? = nil,
                         now: Date = Date()) -> Int64 {
        var freed: Int64 = 0
        let fm = FileManager.default
        // Kapitsa's and Splash's caches share the one limit. Splash's folder for a model is the one Nearloop saw it hold
        // for that model, so it stays while that model loads; a Splash folder never goes as a deleted model's, only by age.
        let splash = splashCaches(in: folders.splashCache)
        let splashModels = Set(splash.compactMap(\.model))
        let doomed = excess(modelCaches(in: folders.promptCache) + splash, limit: limitBytes(setting), keeping: keeping,
                            exists: { splashModels.contains($0) || modelPresent($0) })
        for cache in doomed where (try? fm.removeItem(at: cache.folder)) != nil { freed += cache.bytes }
        for log in logFiles(folders) { freed += trim(log, over: logLimit, keeping: logKeep) }
        for item in folders.temporary.flatMap(children) + ownTemporary(in: folders.systemTemporary) {
            let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            guard now.timeIntervalSince(date) > temporaryAge else { continue }
            let bytes = size(of: item)
            if (try? fm.removeItem(at: item)) != nil { freed += bytes }
        }
        return freed
    }

    /// Deletes the caches chosen. What the loaded model uses is left while `serving`. Returns the bytes freed.
    @discardableResult
    static func clear(_ kinds: Set<Kind>, serving: Bool, _ folders: Folders = .current) -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        func remove(_ url: URL) {
            let bytes = size(of: url)
            if (try? fm.removeItem(at: url)) != nil { freed += bytes }
        }
        for kind in kinds where !(serving && kind.inUseWhileServing) {
            switch kind {
            case .promptCache: children(folders.promptCache).filter { !locked($0.appendingPathComponent("lock")) }.forEach(remove)
            case .splashCache: children(folders.splashCache).filter { !locked($0.appendingPathComponent("lock")) }.forEach(remove)
            case .offloadCache: children(folders.offloadCache).forEach(remove)
            case .logs: logFiles(folders).forEach(remove)
            case .temporary: (folders.temporary.flatMap(children) + ownTemporary(in: folders.systemTemporary)).forEach(remove)
            }
        }
        return freed
    }

    static func children(_ folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    static func logFiles(_ folders: Folders) -> [URL] {
        folders.logs.flatMap { url -> [URL] in
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return [] }
            return isFolder.boolValue ? children(url).filter { $0.pathExtension == "log" } : [url]
        }
    }

    /// Keeps a log's last `keep` bytes, from the start of a line, when it is over `limit`. Returns the bytes freed.
    @discardableResult
    static func trim(_ log: URL, over limit: Int64, keeping keep: Int64) -> Int64 {
        guard let bytes = (try? FileManager.default.attributesOfItem(atPath: log.path)[.size] as? NSNumber)?.int64Value,
              bytes > limit, let handle = try? FileHandle(forReadingFrom: log) else { return 0 }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(bytes - keep))) != nil, var tail = try? handle.readToEnd() else { return 0 }
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) { tail = tail.suffix(from: tail.index(after: newline)) }
        guard (try? tail.write(to: log)) != nil else { return 0 }
        return bytes - Int64(tail.count)
    }
}
