import Foundation

/// Nearloop's own Splash engine: finding it in a release, telling whether this Mac can run it, and installing,
/// replacing and removing it, here from a fake engine served from a file so no network is needed.
enum SplashInstallTests {
    /// A folder shaped like Splash's engine archive's: release.json, the Python and the launcher. `starts`: whether
    /// its `--help` succeeds.
    static func fakeEngine(in folder: URL, name: String, version: String, starts: Bool = true) throws -> URL {
        let root = folder.appendingPathComponent(name)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("python/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("install"), withIntermediateDirectories: true)
        let python = root.appendingPathComponent("python/bin/python3")
        try Data("#!/bin/sh\nexit \(starts ? 0 : 1)\n".utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        try Data().write(to: root.appendingPathComponent("install/launcher.py"))
        try Data().write(to: root.appendingPathComponent("install/families.py"))
        try Data(#"{"version": "\#(version)"}"#.utf8).write(to: root.appendingPathComponent("release.json"))
        try Data("Apache License".utf8).write(to: root.appendingPathComponent("LICENSE"))
        return root
    }

    /// A release whose engine archive, checksum and feed are files in `folder`. `sum`: the checksum to publish, the
    /// archive's own when nil.
    static func release(_ version: String, in folder: URL, starts: Bool = true, sum: String? = nil, minimum: String = "14.0") throws -> SplashUpdate.Release {
        let name = "splash-\(version)-arm64-macos26"
        let staging = folder.appendingPathComponent("stage-\(version)-\(UUID().uuidString.prefix(4))")
        _ = try fakeEngine(in: staging, name: name, version: version, starts: starts)
        let archive = folder.appendingPathComponent("\(name).tar.gz")
        let tar = try Kapitsa.runSync("/usr/bin/tar", ["-czf", archive.path, "-C", staging.path, name], timeout: 60)
        try expectEqual(tar.code, 0, "the archive is made")
        let sha = try sum ?? SplashUpdate.sha256(of: archive)
        let sumFile = folder.appendingPathComponent("\(name).tar.gz.sha256")
        try Data("\(sha)  \(name).tar.gz\n".utf8).write(to: sumFile)
        let feed = folder.appendingPathComponent("appcast-\(version).xml")
        try Data("<rss><channel><item><sparkle:shortVersionString>\(version)</sparkle:shortVersionString><sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion></item></channel></rss>".utf8).write(to: feed)
        let size = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.int64Value ?? 0
        return SplashUpdate.Release(version: version, published: nil, notes: [], page: URL(string: "https://github.com/incoai/splash")!,
                                    dmg: nil, sums: nil, archive: SplashUpdate.Asset(name: archive.lastPathComponent, url: archive, size: size),
                                    archiveSum: sumFile, appcast: feed)
    }

    static func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-splash-install-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static let all: [Test] = [
        Test(name: "splash install: a release gives its engine archive, its checksum file and its feed") {
            let assets: [[String: Any]] = ["appcast.xml", "SHA256SUMS", "splash-1.8.1-arm64-macos26.tar.gz", "splash-1.8.1-arm64-macos26.tar.gz.sha256",
                                           "splash-1.8.1.arm64_tahoe.bottle.tar.gz", "Splash-1.8.1.dmg"].map {
                ["name": $0, "browser_download_url": "https://github.com/incoai/splash/releases/download/1.8.1/\($0)", "size": 141_000_000]
            }
            let data = try JSONSerialization.data(withJSONObject: ["tag_name": "1.8.1", "html_url": "https://github.com/incoai/splash/releases/tag/1.8.1",
                                                                   "body": "", "assets": assets] as [String: Any])
            let found = try SplashUpdate.parse(data)
            try expectEqual(found.archive?.name, "splash-1.8.1-arm64-macos26.tar.gz", "the engine, not Homebrew's bottle")
            try expectEqual(found.archive?.size, 141_000_000)
            try expectEqual(found.archiveSum?.lastPathComponent, "splash-1.8.1-arm64-macos26.tar.gz.sha256")
            try expectEqual(found.appcast?.lastPathComponent, "appcast.xml")
            let bare = try SplashUpdate.parse(SplashUpdateTests.release(tag: "1.9.0", body: "", assets: ["Splash.dmg", "splash-1.8.1-arm64-macos26.tar.gz"]))
            try expect(bare.archive == nil, "an archive of another version isn't this release's engine")
        },
        Test(name: "splash install: the macOS a release needs is read from its feed and compared with this Mac's") {
            let feed = """
            <rss><channel>
            <item><sparkle:shortVersionString>1.9.0</sparkle:shortVersionString><sparkle:minimumSystemVersion>27.0</sparkle:minimumSystemVersion></item>
            <item><sparkle:shortVersionString>1.8.1</sparkle:shortVersionString><sparkle:minimumSystemVersion>26.4</sparkle:minimumSystemVersion></item>
            </channel></rss>
            """
            try expectEqual(SplashInstall.minimumSystem(inAppcast: feed, version: "1.8.1"), "26.4", "the release's own entry")
            try expectEqual(SplashInstall.minimumSystem(inAppcast: feed, version: "2.0"), "27.0", "else the newest entry")
            try expect(SplashInstall.minimumSystem(inAppcast: "<rss></rss>", version: "1.8.1") == nil, "a feed without entries")
            let older = OperatingSystemVersion(majorVersion: 26, minorVersion: 3, patchVersion: 1)
            try expectEqual(SplashInstall.unmet(minimum: "26.4", version: "1.8.1", system: older),
                            "Splash 1.8.1 needs macOS 26.4 or later, and this Mac has macOS 26.3.1.")
            try expectEqual(SplashInstall.unmet(minimum: "26.4", version: "1.8.1", system: OperatingSystemVersion(majorVersion: 15, minorVersion: 5, patchVersion: 0)),
                            "Splash 1.8.1 needs macOS 26.4 or later, and this Mac has macOS 15.5.")
            try expect(SplashInstall.unmet(minimum: "26.4", version: "1.8.1", system: OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)) == nil, "the same version")
            try expect(SplashInstall.unmet(minimum: "26.4", version: "1.8.1", system: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) == nil, "a newer one")
            try expect(SplashInstall.unmet(minimum: nil, version: "1.8.1") == nil, "a feed that doesn't say")
        },
        Test(name: "splash install: an unpacked engine must be the version expected and must start") {
            let folder = try scratch()
            defer { try? FileManager.default.removeItem(at: folder) }
            let good = try fakeEngine(in: folder, name: "good", version: "1.8.1")
            try SplashInstall.check(good, version: "1.8.1")
            do { try SplashInstall.check(good, version: "1.8.2"); throw TestFailure(description: "another version was accepted") }
            catch let failure as Kapitsa.Failure { try expect(failure.localizedDescription.contains("says it is Splash 1.8.1"), failure.localizedDescription) }
            let broken = try fakeEngine(in: folder, name: "broken", version: "1.8.1", starts: false)
            do { try SplashInstall.check(broken, version: "1.8.1"); throw TestFailure(description: "an engine that doesn't start was accepted") }
            catch let failure as Kapitsa.Failure { try expect(failure.localizedDescription.contains("doesn’t start"), failure.localizedDescription) }
            try FileManager.default.removeItem(at: good.appendingPathComponent("release.json"))
            do { try SplashInstall.check(good, version: "1.8.1"); throw TestFailure(description: "a folder without release.json was accepted") }
            catch let failure as Kapitsa.Failure { try expect(failure.localizedDescription.contains("isn’t a Splash engine"), failure.localizedDescription) }
        },
        Test(name: "splash install: installs, is found as Nearloop's, replaces an older version, and is removed", timeout: 60) {
            let served = try scratch()
            defer { try? FileManager.default.removeItem(at: served); try? SplashInstall.remove() }
            try? SplashInstall.remove()
            let first = try await SplashInstall.install(try release("1.8.0", in: served)) { _, _ in }
            try expectEqual(first.version, "1.8.0")
            try expect(SplashInstall.owns(first.root), "the engine is in Nearloop's folder")
            try expectEqual(SplashUpdate.install(of: first), .nearloop)
            try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.0-arm64-macos26")

            let second = try await SplashInstall.install(try release("1.8.1", in: served)) { _, _ in }
            try expectEqual(second.version, "1.8.1")
            try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.1-arm64-macos26", "current moved to the new version")
            let left = try FileManager.default.contentsOfDirectory(atPath: SplashInstall.folder.path).sorted()
            try expectEqual(left, ["current", "splash-1.8.1-arm64-macos26"], "the older version and the work folder are gone")

            try SplashInstall.remove()
            try expect(!FileManager.default.fileExists(atPath: SplashInstall.folder.path), "removed")
            try expect(SplashInstall.installed == nil, "nothing is installed")
        },
        Test(name: "splash install: a bad download, an engine that won't start or a Mac too old leaves the installed one", timeout: 60) {
            let served = try scratch()
            defer { try? FileManager.default.removeItem(at: served); try? SplashInstall.remove() }
            try? SplashInstall.remove()
            _ = try await SplashInstall.install(try release("1.8.0", in: served)) { _, _ in }
            let cases: [(SplashUpdate.Release, String)] = [
                (try release("1.8.1", in: served, sum: String(repeating: "0", count: 64)), "doesn’t match"),
                (try release("1.8.2", in: served, starts: false), "doesn’t start"),
                (try release("1.8.3", in: served, minimum: "99.0"), "needs macOS 99.0"),
            ]
            for (candidate, words) in cases {
                do {
                    _ = try await SplashInstall.install(candidate) { _, _ in }
                    throw TestFailure(description: "\(candidate.version) was installed")
                } catch let failure as Kapitsa.Failure {
                    try expect(failure.localizedDescription.contains(words), failure.localizedDescription)
                }
                try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.0-arm64-macos26", "still the working version after \(candidate.version)")
            }
            let left = try FileManager.default.contentsOfDirectory(atPath: SplashInstall.folder.path).sorted()
            try expectEqual(left, ["current", "splash-1.8.0-arm64-macos26"], "nothing half-installed is left")
        },
        Test(name: "splash install: cancelling leaves nothing behind", timeout: 60) {
            let served = try scratch()
            defer { try? FileManager.default.removeItem(at: served); try? SplashInstall.remove() }
            try? SplashInstall.remove()
            let candidate = try release("1.8.0", in: served)
            let task = Task { try await SplashInstall.install(candidate) { _, _ in } }
            task.cancel()
            do { _ = try await task.value; throw TestFailure(description: "a cancelled install finished") }
            catch is CancellationError {}
            try expect(SplashInstall.installed == nil, "nothing is installed")
            let left = (try? FileManager.default.contentsOfDirectory(atPath: SplashInstall.folder.path)) ?? []
            try expectEqual(left, [], "no work folder is left")
        },
    ]

    /// Downloads and installs Splash's real latest engine into the tests' own folder, checks that it reports the
    /// families it serves on this Mac, and prints how its programs are signed. Only with NEARLOOP_TEST_SPLASH_LIVE=1:
    /// it downloads about 140 MB.
    static let live: [Test] = ProcessInfo.processInfo.environment["NEARLOOP_TEST_SPLASH_LIVE"] == "1" ? [
        Test(name: "splash install (live): Splash's latest engine installs and runs here", timeout: 900) {
            defer { try? SplashInstall.remove() }
            let latest = try await SplashUpdate.latest()
            final class Seen: @unchecked Sendable { let lock = NSLock(); var last = "" }
            let seen = Seen()
            let runtime = try await SplashInstall.install(latest) { words, fraction in
                // Each stage once, and the download at every quarter.
                let line = fraction.map { "\(words) \(Int($0 * 4) * 25)%" } ?? words
                seen.lock.lock(); defer { seen.lock.unlock() }
                if line != seen.last { print("    " + line); seen.last = line }
            }
            try expectEqual(runtime.version, latest.version)
            print("    installed \(runtime.version): \(ByteCountFormatter.string(fromByteCount: SplashInstall.bytesOnDisk, countStyle: .file)) on disk")
            let families = Splash.families(of: runtime)
            print("    families it serves here: \(families.keys.sorted().joined(separator: ", "))")
            try expect(!families.isEmpty, "the engine reports the families it serves on this Mac")
            let engine = try Kapitsa.runSync("/usr/bin/find", [runtime.root.path, "-type", "f", "-perm", "-u+x", "-name", "*.so", "-o", "-type", "f", "-perm", "-u+x", "-not", "-name", "*.*"], timeout: 60)
            var teams: [String: Int] = [:]
            for path in engine.output.split(separator: "\n").prefix(400) {
                let sign = try Kapitsa.runSync("/usr/bin/codesign", ["-dv", String(path)], timeout: 30)
                let team = sign.output.split(separator: "\n").first { $0.hasPrefix("TeamIdentifier=") }.map(String.init)
                    ?? (sign.output.contains("Signature=adhoc") ? "ad hoc" : sign.code == 0 ? "signed, no team" : "not signed")
                teams[team, default: 0] += 1
            }
            print("    signatures: \(teams.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", "))")
        },
    ] : []
}
