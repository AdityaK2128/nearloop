import Foundation

/// Nearloop's own Splash engine: finding Splash's app download in a release, telling whether this Mac can run it,
/// and installing, replacing and removing the engine taken from it. Here the download is a disk image made from a
/// fake app, read from a file, so no network is needed; who "signed" it is simulated (`signatures`), as the tests
/// can't sign as Splash's developer.
enum SplashInstallTests {
    /// A folder shaped like Splash's engine: release.json, the Python and the launcher. `starts`: whether its
    /// `--help` succeeds. `team`: who signed it, as the tests' signature check reads it.
    static func fakeEngine(in folder: URL, name: String, version: String, starts: Bool = true, team: String? = nil,
                           refuses: Bool = false) throws -> URL {
        let root = folder.appendingPathComponent(name)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("python/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("install"), withIntermediateDirectories: true)
        let python = root.appendingPathComponent("python/bin/python3")
        try Data("#!/bin/sh\nexit \(starts ? 0 : 1)\n".utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        if let team { try Data(team.utf8).write(to: root.appendingPathComponent("python/bin/.test-team")) }
        try Data().write(to: root.appendingPathComponent("install/launcher.py"))
        try Data().write(to: root.appendingPathComponent("install/families.py"))
        try Data(#"{"version": "\#(version)"}"#.utf8).write(to: root.appendingPathComponent("release.json"))
        try Data("Apache License".utf8).write(to: root.appendingPathComponent("LICENSE"))
        if refuses {
            // An engine whose device check refuses this Mac, as Splash's own does on a GPU too old for it.
            try fm.createDirectory(at: root.appendingPathComponent("engine"), withIntermediateDirectories: true)
            let engine = root.appendingPathComponent("engine/splash")
            try Data("#!/bin/sh\n[ \"$1\" = device-check ] && { echo 'error: Splash needs Apple GPU family 99 or newer (apple_gpu_family_99_required)' >&2; exit 3; }\nexit 0\n".utf8).write(to: engine)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        }
        return root
    }

    /// Who signed what, as the fake app and engine say: the app's Info.plist names its signer, the engine's Python
    /// a file beside it. An app with no signer, or another than the one asked for, is refused as Nearloop refuses one.
    static let signatures = SplashInstall.Signatures(
        app: { app, team in
            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            guard let signer = info?["NearloopTestSigner"] as? String, team == nil || team == signer else {
                throw Kapitsa.Failure(errorDescription: "The download isn’t signed by Splash’s developer, so it wasn’t installed.")
            }
            return signer
        },
        program: { program, team in teamFile(program) == team },
        team: { teamFile($0) },
        appTeam: { appTeam })

    /// Who signed the Splash app on this Mac, as the tests' signature check reads it: none unless a test says.
    nonisolated(unsafe) static var appTeam: String?

    /// `release` publishing other checksums: `sums`, or none.
    static func release(_ release: SplashUpdate.Release, sums: URL?) -> SplashUpdate.Release {
        SplashUpdate.Release(version: release.version, published: release.published, notes: release.notes, page: release.page,
                             dmg: release.dmg, sums: sums, image: release.image, appcast: release.appcast, engineSource: release.engineSource)
    }

    static func teamFile(_ program: URL) -> String? {
        try? String(contentsOf: program.deletingLastPathComponent().appendingPathComponent(".test-team"), encoding: .utf8)
    }

    /// A release whose app download (a disk image holding a fake Splash.app), checksums and feed are files in
    /// `folder`. `appVersion`: what the app says it is; `sum`: the checksum to publish, the image's own when nil.
    static func release(_ version: String, in folder: URL, starts: Bool = true, signer: String? = "TEAMA", appVersion: String? = nil,
                        identifier: String = "ai.inco.splash", sum: String? = nil, minimum: String = "14.0",
                        refuses: Bool = false) throws -> SplashUpdate.Release {
        let fm = FileManager.default
        let staging = folder.appendingPathComponent("stage-\(version)-\(UUID().uuidString.prefix(4))")
        let app = staging.appendingPathComponent("Splash.app")
        let resources = app.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": appVersion ?? version]
        if let signer { info["NearloopTestSigner"] = signer }
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        _ = try fakeEngine(in: resources, name: "splash", version: appVersion ?? version, starts: starts, team: signer, refuses: refuses)
        let name = "Splash-\(version).dmg"
        let image = folder.appendingPathComponent(name)
        // makehybrid writes an image at once, where hdiutil create takes seconds.
        try? fm.removeItem(at: image)
        let made = try Kapitsa.runSync("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-hfs", "-default-volume-name", "Splash",
                                                            "-o", image.path, staging.path], timeout: 120)
        try expectEqual(made.code, 0, "the disk image is made: \(made.output)")
        try? fm.removeItem(at: staging)
        let sums = folder.appendingPathComponent("SHA256SUMS-\(version)")
        try Data("\(try sum ?? SplashUpdate.sha256(of: image))  \(name)\n".utf8).write(to: sums)
        let feed = folder.appendingPathComponent("appcast-\(version).xml")
        try Data("<rss><channel><item><sparkle:shortVersionString>\(version)</sparkle:shortVersionString><sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion></item></channel></rss>".utf8).write(to: feed)
        let size = (try? fm.attributesOfItem(atPath: image.path)[.size] as? NSNumber)?.int64Value ?? 0
        return SplashUpdate.Release(version: version, published: nil, notes: [], page: URL(string: "https://github.com/incoai/splash")!,
                                    dmg: image, sums: sums, image: SplashUpdate.Asset(name: name, url: image, size: size), appcast: feed)
    }

    /// `release` whose engine's device rules, served from `folder`, need GPU family `family`.
    static func needingGPU(_ family: Int, _ release: SplashUpdate.Release, in folder: URL) throws -> SplashUpdate.Release {
        let source = folder.appendingPathComponent("DeviceCapabilities-\(release.version).cpp")
        try Data("constexpr int kMinimumAppleGpuFamily = \(family);\n".utf8).write(to: source)
        var needing = release
        needing.engineSource = source
        return needing
    }

    static func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-splash-install-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Runs `body` with the tests' signature check and an empty engine folder, then removes both.
    @MainActor
    static func withFakes(_ body: (URL) async throws -> Void) async throws {
        let served = try scratch()
        SplashInstall.signatures = signatures
        try? SplashInstall.remove()
        defer {
            SplashInstall.signatures = SplashInstall.developerID
            try? SplashInstall.remove()
            try? FileManager.default.removeItem(at: served)
        }
        try await body(served)
    }

    static func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: SplashInstall.folder.path)) ?? []).sorted()
    }

    static let all: [Test] = [
        Test(name: "splash install: a release gives its app download with its size, and its feed") {
            let assets: [[String: Any]] = ["appcast.xml", "SHA256SUMS", "splash-1.8.1-arm64-macos26.tar.gz", "Splash.dmg", "Splash-1.8.1.dmg"].map {
                ["name": $0, "browser_download_url": "https://github.com/incoai/splash/releases/download/1.8.1/\($0)", "size": 192_674_024]
            }
            let data = try JSONSerialization.data(withJSONObject: ["tag_name": "1.8.1", "html_url": "https://github.com/incoai/splash/releases/tag/1.8.1",
                                                                   "body": "", "assets": assets] as [String: Any])
            let found = try SplashUpdate.parse(data)
            try expectEqual(found.image?.name, "Splash-1.8.1.dmg", "the versioned image")
            try expectEqual(found.image?.size, 192_674_024)
            try expectEqual(found.image?.url, found.dmg)
            try expectEqual(found.appcast?.lastPathComponent, "appcast.xml")
            try expect(try SplashUpdate.parse(SplashUpdateTests.release(tag: "1.9.0", body: "", assets: ["splash-1.9.0-arm64-macos26.tar.gz"])).image == nil,
                       "a release without an app download has nothing to install from")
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
        Test(name: "splash install: the GPU a release needs is read from its engine's rules and compared with this Mac's") {
            try expectEqual(SplashInstall.requiredGPUFamily(inSource: "static constexpr uint32_t kMinimumAppleGpuFamily = 9;"), 9)
            try expectEqual(SplashInstall.requiredGPUFamily(inSource: #"static_assert(kMinimumAppleGpuFamily == 7, "x");"#), 7)
            try expectEqual(SplashInstall.requiredGPUFamily(inSource: #"return "apple_gpu_family_9_required";"#), 9)
            try expect(SplashInstall.requiredGPUFamily(inSource: "int main() {}") == nil, "rules that don't say")
            let older = SplashInstall.GPU(family: 8, name: "Apple GPU A")
            try expectEqual(SplashInstall.gpuUnmet(required: 9, version: "1.9.0", gpu: older),
                            "Splash 1.9.0 needs a GPU of Apple family 9 or newer, and this Mac’s Apple GPU A is family 8.")
            try expect(SplashInstall.gpuUnmet(required: 7, version: "1.8.2-m1.1", gpu: older) == nil, "new enough")
            try expect(SplashInstall.gpuUnmet(required: 8, version: "1.9.0", gpu: older) == nil, "exactly the family needed")
            try expect(SplashInstall.gpuUnmet(required: nil, version: "1.9.0", gpu: older) == nil, "rules that couldn't be read")
            try expect(SplashInstall.gpuUnmet(required: 9, version: "1.9.0", gpu: nil) == nil, "a GPU Metal can't read")
            let here = SplashInstall.thisGPU()
            try expect((here?.family ?? 0) >= 1 && here?.name.isEmpty == false, "Metal reads this Mac's GPU family and name")
        },
        Test(name: "splash install: a release's engine rules are found at its own tag") {
            let json = #"{"tag_name": "1.8.2-m1.1", "html_url": "https://github.com/o/r/releases/tag/1.8.2-m1.1", "assets": []}"#
            let release = try SplashUpdate.parse(Data(json.utf8), repository: "o/r")
            try expectEqual(release.engineSource?.absoluteString, "https://raw.githubusercontent.com/o/r/1.8.2-m1.1/runtime/metal/DeviceCapabilities.cpp")
        },
        Test(name: "splash install: an engine must be the version expected and must start") {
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
            catch let failure as Kapitsa.Failure { try expect(failure.localizedDescription.contains("no Splash engine"), failure.localizedDescription) }
        },
        Test(name: "splash install: the engine is taken from the app, found as Nearloop's, replaced by a newer one, and removed", timeout: 60) {
            try await withFakes { served in
                let first = try await SplashInstall.install(try release("1.8.0", in: served)) { _, _ in }
                try expectEqual(first.version, "1.8.0")
                try expect(SplashInstall.owns(first.root), "the engine is in Nearloop's folder")
                try expectEqual(SplashUpdate.install(of: first), .nearloop)
                try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.0")
                try expectEqual(SplashInstall.installedTeam, "TEAMA", "who signed it is known for the next update")
                try expect(FileManager.default.fileExists(atPath: first.root.appendingPathComponent("LICENSE").path), "Splash's licence comes along")
                try expect(!FileManager.default.fileExists(atPath: first.root.appendingPathComponent("Contents").path), "only the engine, not the app")

                let second = try await SplashInstall.install(try release("1.8.1", in: served)) { _, _ in }
                try expectEqual(second.version, "1.8.1")
                try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.1", "current moved to the new version")
                try expectEqual(leftovers(), ["current", "splash-1.8.1"], "the older version, the download and the work folder are gone")

                try SplashInstall.remove()
                try expect(!FileManager.default.fileExists(atPath: SplashInstall.folder.path), "removed")
                try expect(SplashInstall.installed == nil, "nothing is installed")
            }
        },
        Test(name: "splash install: a download that isn't Splash's, signed by another developer, damaged, broken or too new for this Mac leaves the installed one", timeout: 60) {
            try await withFakes { served in
                _ = try await SplashInstall.install(try release("1.8.0", in: served)) { _, _ in }
                let cases: [(SplashUpdate.Release, String)] = [
                    (try release("1.8.1", in: served, sum: String(repeating: "0", count: 64)), "doesn’t match"),
                    (try release("1.8.2", in: served, signer: nil), "isn’t signed by Splash’s developer"),
                    (try release("1.8.3", in: served, signer: "TEAMB"), "isn’t signed by Splash’s developer"),
                    (try release("1.8.4", in: served, identifier: "com.example.other"), "isn’t Splash"),
                    (try release("1.8.5", in: served, appVersion: "1.8.4"), "is Splash 1.8.4, not 1.8.5"),
                    (try release("1.8.6", in: served, starts: false), "doesn’t start"),
                    (try release("1.8.7", in: served, minimum: "99.0"), "needs macOS 99.0"),
                    (try release("1.8.8", in: served, refuses: true), "can’t run on this Mac, so it wasn’t installed: Splash needs Apple GPU family 99"),
                    (try needingGPU(99, release("1.8.9", in: served), in: served), "needs a GPU of Apple family 99 or newer"),
                ]
                for (candidate, words) in cases {
                    do {
                        _ = try await SplashInstall.install(candidate) { _, _ in }
                        throw TestFailure(description: "\(candidate.version) was installed")
                    } catch let failure as Kapitsa.Failure {
                        try expect(failure.localizedDescription.contains(words), "\(candidate.version): \(failure.localizedDescription)")
                    }
                    try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.0", "still the working version after \(candidate.version)")
                }
                try expectEqual(leftovers(), ["current", "splash-1.8.0"], "nothing half-installed is left, and nothing stays mounted")
                let mounts = try Kapitsa.runSync("/sbin/mount", [], timeout: 10).output
                try expect(!mounts.contains(SplashInstall.folder.path), "every disk image was detached")
            }
        },
        Test(name: "splash install: a first install comes from the Splash app's developer, and only with Splash's checksum for it", timeout: 60) {
            try await withFakes { served in
                defer { appTeam = nil }
                func refused(_ candidate: SplashUpdate.Release, _ words: String) async throws {
                    var installed = false
                    do { _ = try await SplashInstall.install(candidate) { _, _ in }; installed = true }
                    catch { try expect(words.isEmpty || error.localizedDescription.contains(words), error.localizedDescription) }
                    try expect(!installed && SplashInstall.installed == nil, "refused for: \(words.isEmpty ? "no checksum file" : words)")
                }
                appTeam = "TEAMB"
                try await refused(try release("1.8.0", in: served), "isn’t signed by Splash’s developer")
                appTeam = "TEAMA"
                let good = try release("1.8.1", in: served)
                let other = served.appendingPathComponent("SHA256SUMS-other")
                try Data("\(String(repeating: "a", count: 64))  Splash-other.dmg\n".utf8).write(to: other)
                try await refused(release(good, sums: other), "couldn’t be read")
                try await refused(release(good, sums: served.appendingPathComponent("missing")), "")
                try await refused(release(good, sums: nil), "publishes no checksums")
                _ = try await SplashInstall.install(good) { _, _ in }
                try expectEqual(SplashInstall.installed?.lastPathComponent, "splash-1.8.1", "from the app's developer, with its checksum")
            }
        },
        Test(name: "splash install: cancelling leaves nothing behind", timeout: 60) {
            try await withFakes { served in
                let candidate = try release("1.8.0", in: served)
                let task = Task { try await SplashInstall.install(candidate) { _, _ in } }
                task.cancel()
                do { _ = try await task.value; throw TestFailure(description: "a cancelled install finished") }
                catch is CancellationError {}
                try expect(SplashInstall.installed == nil, "nothing is installed")
                try expectEqual(leftovers(), [], "no work folder is left")
            }
        },
    ]

    /// Downloads and installs Splash's real latest engine into the tests' own folder, checks that it reports the
    /// families it serves on this Mac, and prints how its programs are signed. Only with NEARLOOP_TEST_SPLASH_LIVE=1:
    /// it downloads Splash's app (about 190 MB).
    static let live: [Test] = ProcessInfo.processInfo.environment["NEARLOOP_TEST_SPLASH_LIVE"] == "1" ? [
        Test(name: "splash install (live): Splash's latest engine installs and runs here", timeout: 900) {
            SplashInstall.signatures = SplashInstall.developerID
            try? SplashInstall.remove()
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
            let python = runtime.root.appendingPathComponent("python/bin/python3")
            let team = SplashInstall.installedTeam
            print("    signed by team: \(team ?? "none")")
            try expect(team != nil, "the installed engine is signed with a Developer ID")
            try expect(SplashUpdate.developerTeam(of: python, identifier: nil, team: team) != nil, "its developer is accepted")
            try expect(SplashUpdate.developerTeam(of: python, identifier: nil, team: "ZZZZZZZZZZ") == nil, "another developer is refused")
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
