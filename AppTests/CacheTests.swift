import Foundation

/// Caches: the prompt cache's limit, which models' caches go, logs trimmed to their end, temporary files by age, and
/// Clear Caches. Every test works in a folder of its own, never on this Mac's caches.
enum CacheTests {
    static func makeFolders() throws -> (Caches.Folders, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-cachetest-\(UUID().uuidString)")
        let folders = Caches.Folders(promptCache: root.appendingPathComponent("prefix-cache"),
                                     splashCache: root.appendingPathComponent("splash-cache"),
                                     offloadCache: root.appendingPathComponent("offload-cache"),
                                     logs: [root.appendingPathComponent("logs")],
                                     temporary: [root.appendingPathComponent("tmp")],
                                     systemTemporary: root.appendingPathComponent("system-tmp"))
        for url in [folders.promptCache, folders.splashCache, folders.offloadCache, folders.logs[0], folders.temporary[0], folders.systemTemporary] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return (folders, root)
    }

    /// A model's cache as Kapitsa writes one: about.txt naming the model, a lock file dated `used`, and `bytes` of KV.
    @discardableResult
    static func cache(_ name: String, model: String, bytes: Int, used: Date, in folders: Caches.Folders) throws -> URL {
        let folder = folders.promptCache.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("kv"), withIntermediateDirectories: true)
        try "Kapitsa SSD prefix cache, state format 1\nmodel: \(model)\n".write(to: folder.appendingPathComponent("about.txt"), atomically: true, encoding: .utf8)
        try Data(count: bytes).write(to: folder.appendingPathComponent("kv/block"))
        let lock = folder.appendingPathComponent("lock")
        FileManager.default.createFile(atPath: lock.path, contents: nil)
        try FileManager.default.setAttributes([.modificationDate: used], ofItemAtPath: lock.path)
        return folder
    }

    /// A Splash prompt cache folder as Splash writes one: named by a hash, no model named, a lock file dated `used`.
    @discardableResult
    static func splashCache(_ name: String, bytes: Int, used: Date, in folders: Caches.Folders) throws -> URL {
        let folder = folders.splashCache.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: bytes).write(to: folder.appendingPathComponent("kv.slots"))
        let lock = folder.appendingPathComponent("lock")
        FileManager.default.createFile(atPath: lock.path, contents: nil)
        try FileManager.default.setAttributes([.modificationDate: used], ofItemAtPath: lock.path)
        return folder
    }

    static let all: [Test] = [
        Test(name: "caches: the loading model's Splash cache stays, and Kapitsa's and Splash's caches share the limit") {
            let (folders, root) = try makeFolders()
            defer {
                try? FileManager.default.removeItem(at: root)
                Prefs.defaults.removeObject(forKey: "splashCacheFolders")
            }
            let now = Date()
            Prefs.rememberSplashCache("hash-x", for: "/models/splash-x")
            try splashCache("hash-x", bytes: 600_000, used: now.addingTimeInterval(-3 * 86400), in: folders)
            try splashCache("hash-y", bytes: 600_000, used: now.addingTimeInterval(-2 * 86400), in: folders)
            try cache("kapitsa", model: root.path, bytes: 600_000, used: now.addingTimeInterval(-86400), in: folders)
            Caches.maintain(folders, setting: "1M", keeping: "/models/splash-x", now: now)
            try expectEqual(Caches.children(folders.splashCache).map(\.lastPathComponent), ["hash-x"], "the loading model's stays, though oldest")
            try expectEqual(Caches.children(folders.promptCache).count, 0, "together over the limit: Kapitsa's goes too")
            Caches.maintain(folders, setting: "auto", now: now)
            try expectEqual(Caches.children(folders.splashCache).count, 1, "a Splash model not on this Mac's disk isn't taken for deleted")
            Prefs.rememberSplashCache("hash-x", for: "/models/splash-z")
            try expectEqual(Prefs.splashCacheFolders, ["/models/splash-z": "hash-x"], "a folder belongs to one model")
        },
        Test(name: "caches: Splash's prompt cache is measured, kept within the limit oldest first, and cleared unless in use") {
            let (folders, root) = try makeFolders()
            defer { try? FileManager.default.removeItem(at: root) }
            let now = Date()
            try splashCache("old", bytes: 600_000, used: now.addingTimeInterval(-3 * 86400), in: folders)
            try splashCache("new", bytes: 600_000, used: now.addingTimeInterval(-60), in: folders)
            try expect((Caches.sizes(folders)[.splashCache] ?? 0) >= 1_200_000, "measured")
            Caches.maintain(folders, setting: "auto", now: now)
            try expectEqual(Caches.children(folders.splashCache).count, 2, "automatic: Splash keeps its own within it")
            Caches.maintain(folders, setting: "1M", now: now)
            try expectEqual(Caches.children(folders.splashCache).map(\.lastPathComponent), ["new"], "over the limit: the oldest goes")
            let busy = try splashCache("busy", bytes: 1000, used: now, in: folders)
            let fd = open(busy.appendingPathComponent("lock").path, O_RDONLY)
            defer { close(fd) }
            try expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "held as Splash holds it")
            Caches.clear([.splashCache], serving: true, folders)
            try expectEqual(Caches.children(folders.splashCache).count, 2, "a model loaded: kept")
            Caches.clear([.splashCache], serving: false, folders)
            try expectEqual(Caches.children(folders.splashCache).map(\.lastPathComponent), ["busy"], "only the one Splash holds stays")
        },
        Test(name: "caches: the limit setting reads as bytes") {
            try expectEqual(Caches.limitBytes("5G"), 5 * 1_073_741_824)
            try expectEqual(Caches.limitBytes("512M"), 512 * 1_048_576)
            try expectEqual(Caches.limitBytes("0"), 0)
            try expectEqual(Caches.limitBytes("auto"), nil)
            try expectEqual(Caches.limitBytes(""), nil)
        },
        Test(name: "caches: a gone model's cache goes, then the least recently used until within the limit") {
            let (folders, root) = try makeFolders()
            defer { try? FileManager.default.removeItem(at: root) }
            let models = root.appendingPathComponent("models")
            for name in ["old", "mid", "new", "loading"] {
                try FileManager.default.createDirectory(at: models.appendingPathComponent(name), withIntermediateDirectories: true)
            }
            let now = Date()
            try cache("a", model: models.appendingPathComponent("old").path, bytes: 400_000, used: now.addingTimeInterval(-3000), in: folders)
            try cache("b", model: models.appendingPathComponent("mid").path, bytes: 400_000, used: now.addingTimeInterval(-2000), in: folders)
            try cache("c", model: models.appendingPathComponent("new").path, bytes: 400_000, used: now.addingTimeInterval(-1000), in: folders)
            try cache("d", model: models.appendingPathComponent("deleted").path, bytes: 100_000, used: now, in: folders)
            try cache("e", model: models.appendingPathComponent("loading").path, bytes: 400_000, used: now.addingTimeInterval(-9000), in: folders)
            // 1 MB: the loading model's cache stays whatever its age; "deleted" goes; then "old", then "mid".
            let freed = Caches.maintain(folders, setting: "1M", keeping: models.appendingPathComponent("loading").path, now: now)
            let left = Set(Caches.children(folders.promptCache).map(\.lastPathComponent))
            try expectEqual(left, ["c", "e"], "kept")
            try expect(freed >= 900_000, "freed \(freed)")
        },
        Test(name: "caches: Automatic keeps every present model's cache; Off clears all; one in use is never touched") {
            let (folders, root) = try makeFolders()
            defer { try? FileManager.default.removeItem(at: root) }
            let model = root.appendingPathComponent("model")
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            try cache("a", model: model.path, bytes: 300_000, used: Date(), in: folders)
            let busy = try cache("b", model: model.path + "-2", bytes: 300_000, used: Date(), in: folders)
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: model.path + "-2"), withIntermediateDirectories: true)
            Caches.maintain(folders, setting: "auto")
            try expectEqual(Caches.children(folders.promptCache).count, 2, "auto keeps both")
            // An engine holds b's lock: Off clears a, not b.
            let fd = open(busy.appendingPathComponent("lock").path, O_RDONLY)
            defer { close(fd) }
            try expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "took the lock")
            try expect(Caches.locked(busy.appendingPathComponent("lock")), "seen as locked")
            Caches.maintain(folders, setting: "0")
            try expectEqual(Caches.children(folders.promptCache).map(\.lastPathComponent), ["b"], "off clears all but the one in use")
            Caches.clear([.promptCache], serving: false, folders)
            try expectEqual(Caches.children(folders.promptCache).map(\.lastPathComponent), ["b"], "clear leaves the one in use")
        },
        Test(name: "caches: a long log keeps its last lines; temporary files go after a day") {
            let (folders, root) = try makeFolders()
            defer { try? FileManager.default.removeItem(at: root) }
            let log = folders.logs[0].appendingPathComponent("serve-8000.log")
            let line = String(repeating: "x", count: 99) + "\n"
            try String(repeating: line, count: 3000).appending("last line\n").write(to: log, atomically: true, encoding: .utf8)
            let freed = Caches.trim(log, over: 100_000, keeping: 10_000)
            let text = try String(contentsOf: log, encoding: .utf8)
            try expect(freed > 280_000 && text.utf8.count <= 10_000, "trimmed to \(text.utf8.count)")
            try expect(text.hasSuffix("last line\n") && (text.hasPrefix("x") || text.hasPrefix("last")), "whole lines kept")
            try expectEqual(Caches.trim(log, over: 100_000, keeping: 10_000), 0, "a short log stays")

            let now = Date()
            let old = folders.systemTemporary.appendingPathComponent("nearloop-upload-old")
            let fresh = folders.systemTemporary.appendingPathComponent("nearloop-upload-new")
            let other = folders.systemTemporary.appendingPathComponent("someone-else")
            for url in [old, fresh, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86400)], ofItemAtPath: old.path)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86400)], ofItemAtPath: other.path)
            Caches.maintain(folders, setting: "auto", now: now)
            let left = Set(Caches.children(folders.systemTemporary).map(\.lastPathComponent))
            try expectEqual(left, ["nearloop-upload-new", "someone-else"], "only Nearloop's old items go")
        },
        Test(name: "caches: Clear Caches leaves what a loaded model uses, and sizes add up") {
            let (folders, root) = try makeFolders()
            defer { try? FileManager.default.removeItem(at: root) }
            try cache("a", model: "/nowhere", bytes: 200_000, used: Date(), in: folders)
            try Data(count: 50_000).write(to: folders.logs[0].appendingPathComponent("splash-8001.log"))
            try Data(count: 70_000).write(to: folders.temporary[0].appendingPathComponent("scratch.bin"))
            let sizes = Caches.sizes(folders)
            try expect((sizes[.promptCache] ?? 0) >= 200_000 && (sizes[.logs] ?? 0) >= 50_000 && (sizes[.temporary] ?? 0) >= 70_000, "sizes \(sizes)")
            Caches.clear(Set(Caches.Kind.allCases), serving: true, folders)
            try expectEqual(Caches.children(folders.promptCache).count, 1, "serving: prompt cache stays")
            try expectEqual(Caches.children(folders.logs[0]).count, 1, "serving: logs stay")
            try expectEqual(Caches.children(folders.temporary[0]).count, 0, "temporary files go")
            Caches.clear(Set(Caches.Kind.allCases), serving: false, folders)
            try expectEqual(Caches.children(folders.promptCache).count + Caches.children(folders.logs[0]).count, 0, "idle: all go")
        },
    ]
}

extension CacheTests {
    static let drives: [Test] = [
        Test(name: "caches: a model on a drive that isn't connected, or behind a link, counts as present") {
            try expect(Caches.modelPresent("/Volumes/NoSuchDrive-\(UUID().uuidString)/models/x"), "unplugged drive")
            try expect(!Caches.modelPresent("/tmp/nearloop-no-such-model-\(UUID().uuidString)"), "deleted model")
            let (_, root) = try makeFolders()
            defer { try? FileManager.default.removeItem(at: root) }
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Volumes/NoSuchDrive/model")
            try expect(Caches.modelPresent(link.path), "link to an unreachable model")
        },
    ]
}
