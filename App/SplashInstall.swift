import Foundation
import Metal
import SwiftUI

/// Splash's engine as Nearloop installs it, for a Mac with neither the Splash app nor Homebrew's Splash. It's taken
/// from the app download each Splash release publishes, the one signed by Splash's developer and notarized by Apple:
/// Nearloop checks the download against the release's checksums, checks the app is Splash's, signed with a Developer
/// ID (by the same developer as the engine it replaces) and accepted by Gatekeeper, and copies out only its engine.
/// No app is installed. The engine goes in Application Support/Nearloop/Splash/splash-<version>, with `current`
/// pointing at the version in use, once it says it is that version and starts (`splash --help`). A failed or
/// cancelled install leaves the version in use as it was. Older versions are deleted once nothing runs from them.
/// What Splash downloads (its models) lives in Splash's own folders and stays when the engine is removed.
enum SplashInstall {
    /// Where Nearloop keeps the engine.
    static var folder: URL { AppPaths.support.appendingPathComponent("Splash", isDirectory: true) }
    /// The link to the version in use.
    static var current: URL { folder.appendingPathComponent("current") }

    /// The version folder `current` points at, if it holds an engine.
    static var installed: URL? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else { return nil }
        let url = target.hasPrefix("/") ? URL(fileURLWithPath: target) : folder.appendingPathComponent(target)
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("release.json").path) ? url.standardizedFileURL : nil
    }

    /// Whether a runtime is the one Nearloop installed.
    static func owns(_ root: URL) -> Bool {
        let base = folder.resolvingSymlinksInPath().path + "/"
        return root.resolvingSymlinksInPath().path.hasPrefix(base)
    }

    // MARK: Requirements

    /// The macOS a release needs, from its entry in the Splash app's update feed (`sparkle:minimumSystemVersion`).
    static func minimumSystem(inAppcast feed: String, version: String) -> String? {
        let items = feed.components(separatedBy: "<item>").dropFirst()
        let item = items.first { $0.contains("<sparkle:shortVersionString>\(version)</sparkle:shortVersionString>") } ?? items.first
        guard let item, let start = item.range(of: "<sparkle:minimumSystemVersion>"),
              let end = item.range(of: "</sparkle:minimumSystemVersion>", range: start.upperBound..<item.endIndex) else { return nil }
        let value = item[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// Why this Mac can't run a Splash that needs `minimum`, in words; nil when it can.
    static func unmet(minimum: String?, version: String,
                      system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String? {
        guard let minimum else { return nil }
        let have = "\(system.majorVersion).\(system.minorVersion)" + (system.patchVersion > 0 ? ".\(system.patchVersion)" : "")
        guard Updater.isNewer(minimum, than: have) else { return nil }
        return "Splash \(version) needs macOS \(minimum) or later, and this Mac has macOS \(have)."
    }

    /// Why this Mac can't run `release`, its macOS or its GPU; nil when it can or Splash doesn't say.
    static func unmet(_ release: SplashUpdate.Release) async -> String? {
        if let why = await systemUnmet(release) { return why }
        return gpuUnmet(required: await requiredGPUFamily(of: release), version: release.version)
    }

    /// Why this Mac's macOS can't run `release`; nil when it can or the feed doesn't say.
    static func systemUnmet(_ release: SplashUpdate.Release) async -> String? {
        guard let feed = release.appcast, let (data, response) = try? await URLSession.shared.data(from: feed) else { return nil }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { return nil }
        return unmet(minimum: minimumSystem(inAppcast: String(decoding: data, as: UTF8.self), version: release.version),
                     version: release.version)
    }

    // MARK: The GPU

    /// This Mac's GPU: the newest Apple GPU family Metal says it supports (`MTLGPUFamily.appleN`), and its name.
    struct GPU: Equatable {
        let family: Int
        let name: String
    }

    static func thisGPU(_ device: MTLDevice? = MTLCreateSystemDefaultDevice()) -> GPU? {
        guard let device else { return nil }
        // Each family includes the ones before it, so the first one it lacks ends the count.
        var family = 0
        while family < 64, let next = MTLGPUFamily(rawValue: MTLGPUFamily.apple1.rawValue + family), device.supportsFamily(next) {
            family += 1
        }
        return family > 0 ? GPU(family: family, name: device.name) : nil
    }

    /// The Apple GPU family a Splash engine's device rules require (its `kMinimumAppleGpuFamily`); nil when they
    /// don't say.
    static func requiredGPUFamily(inSource source: String) -> Int? {
        for pattern in [#"kMinimumAppleGpuFamily\s*=+\s*(\d+)"#, #"apple_gpu_family_(\d+)_required"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
                  let range = Range(match.range(at: 1), in: source) else { continue }
            return Int(source[range])
        }
        return nil
    }

    /// The Apple GPU family `release`'s engine requires, read from its source at that release; nil when it can't be read.
    static func requiredGPUFamily(of release: SplashUpdate.Release) async -> Int? {
        guard let source = release.engineSource,
              let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: source, timeoutInterval: 15)) else { return nil }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { return nil }
        return requiredGPUFamily(inSource: String(decoding: data, as: UTF8.self))
    }

    /// Why `gpu` can't run a Splash that needs GPU family `required`, in words; nil when it can or either isn't known.
    static func gpuUnmet(required: Int?, version: String, gpu: GPU? = thisGPU()) -> String? {
        guard let required, let gpu, gpu.family < required else { return nil }
        return "Splash \(version) needs a GPU of Apple family \(required) or newer, and this Mac’s \(gpu.name) is family \(gpu.family)."
    }

    // MARK: Installing

    /// How a downloaded Splash app and the engine copied out of it are checked. The tests, which can't sign as
    /// Splash's developer, put their own checks here.
    struct Signatures {
        /// Checks the app (any developer when the team is nil) and gives the team that signed it.
        var app: (URL, String?) throws -> String
        /// Whether a program is signed by that team.
        var program: (URL, String) -> Bool
        /// The team that signed a program, if any.
        var team: (URL) -> String?
        /// The team that signed the Splash app on this Mac, if one is there and validly signed.
        var appTeam: () -> String?
    }

    static let developerID = Signatures(
        app: { try SplashUpdate.signedBySplash($0, team: $1) },
        program: { SplashUpdate.developerTeam(of: $0, identifier: nil, team: $1) != nil },
        team: { Updater.signingTeam(of: $0) },
        appTeam: { SplashUpdate.installedAppTeam() })
    #if NEARLOOP_TESTS
    nonisolated(unsafe) static var signatures = developerID
    #else
    static let signatures = developerID
    #endif

    /// The developer that signed the engine in use: an update must come from the same one.
    static var installedTeam: String? {
        installed.flatMap { signatures.team($0.appendingPathComponent("python/bin/python3")) }
    }

    /// Installs `release`'s engine and makes it the one in use. `step` names each stage, with the fraction done
    /// while downloading. Cancelling the calling task stops it and leaves the engine in use as it was.
    static func install(_ release: SplashUpdate.Release, step: @escaping @Sendable (String, Double?) -> Void) async throws -> Splash.Runtime {
        guard let image = release.image else {
            throw Kapitsa.Failure(errorDescription: "Splash \(release.version) publishes no signed app download, so its engine wasn’t installed.")
        }
        if let why = await unmet(release) { throw Kapitsa.Failure(errorDescription: why) }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try roomCheck(image.size)
        let team = installedTeam

        // Downloaded and copied beside the versions, on their volume, so the finished folder moves into place whole.
        let work = folder.appendingPathComponent(".install-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        step("Downloading Splash \(release.version)…", 0)
        let file = try await FileDownload.run(image.url, to: work.appendingPathComponent("Splash.dmg")) { fraction in
            step("Downloading Splash \(release.version)…", fraction)
        }
        try Task.checkCancellation()

        step("Checking the download…", nil)
        try await SplashUpdate.verifyChecksum(of: file, named: image.name, in: release)
        try Task.checkCancellation()

        step("Checking Splash’s signature…", nil)
        let mount = work.appendingPathComponent("mount", isDirectory: true)
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = try Kapitsa.runSync("/usr/bin/hdiutil", ["attach", file.path, "-nobrowse", "-readonly", "-noautoopen", "-quiet", "-mountpoint", mount.path], timeout: 300)
        guard attach.code == 0 else { throw Kapitsa.Failure(errorDescription: "The download couldn’t be opened. It may be damaged; try again.") }
        var mounted = true
        func detach() {
            guard mounted else { return }
            mounted = false
            _ = try? Kapitsa.runSync("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"], timeout: 120)
        }
        defer { detach() }
        guard let appName = try fm.contentsOfDirectory(atPath: mount.path).first(where: { $0.hasSuffix(".app") }) else {
            throw Kapitsa.Failure(errorDescription: "The download doesn’t contain the Splash app, so nothing was installed.")
        }
        let app = mount.appendingPathComponent(appName)
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        guard info["CFBundleIdentifier"] as? String == SplashUpdate.appIdentifier else {
            throw Kapitsa.Failure(errorDescription: "The download isn’t Splash, so it wasn’t installed.")
        }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        guard version == release.version else {
            throw Kapitsa.Failure(errorDescription: "The download is Splash \(version), not \(release.version), so it wasn’t installed.")
        }
        // An update must come from the installed engine's developer, and a first install from the developer of the
        // Splash app on this Mac when there is one. With neither, it must still be Splash, signed with a Developer ID,
        // notarized by Apple, and the download Splash published (its checksum).
        let signer = try signatures.app(app, team ?? signatures.appTeam())
        try Task.checkCancellation()

        step("Copying the engine…", nil)
        let name = "splash-\(release.version)"
        let candidate = work.appendingPathComponent(name, isDirectory: true)
        let copy = try Kapitsa.runSync("/usr/bin/ditto", [app.appendingPathComponent(Splash.appRuntime).path, candidate.path], timeout: 900)
        guard copy.code == 0 else { throw Kapitsa.Failure(errorDescription: "Splash’s engine couldn’t be copied out of the download. Try again.") }
        detach()
        try? fm.removeItem(at: file)
        // The copy must still be the code that was checked, and a whole engine of this version that starts.
        guard signatures.program(candidate.appendingPathComponent("python/bin/python3"), signer) else {
            throw Kapitsa.Failure(errorDescription: "The copied engine isn’t signed by Splash’s developer, so it wasn’t installed.")
        }
        try check(candidate, version: release.version)
        // The engine's own rules have the last word, whatever could be read before the download.
        if let engine = Splash.runtime(at: candidate), let why = Splash.deviceProblem(of: engine) {
            throw Kapitsa.Failure(errorDescription: "Splash \(release.version) can’t run on this Mac, so it wasn’t installed: \(why)")
        }
        try Task.checkCancellation()

        step("Installing…", nil)
        let destination = folder.appendingPathComponent(name, isDirectory: true)
        if fm.fileExists(atPath: destination.path) {
            // The same version already here, perhaps half removed: it's replaced unless something runs from it.
            if SplashUpdater.processRunning(under: destination.resolvingSymlinksInPath().path) {
                throw Kapitsa.Failure(errorDescription: "Splash \(release.version) is running. Stop it, then try again.")
            }
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: candidate, to: destination)
        try point(at: name)
        prune()
        guard let runtime = Splash.runtime(at: destination) else {
            throw Kapitsa.Failure(errorDescription: "Splash \(release.version) was installed but can’t be found. Try again.")
        }
        return runtime
    }

    /// The unpacked engine must be a whole runtime of `version` that starts.
    static func check(_ candidate: URL, version: String) throws {
        guard let runtime = Splash.runtime(at: candidate) else {
            throw Kapitsa.Failure(errorDescription: "The download holds no Splash engine Nearloop can use, so it wasn’t installed.")
        }
        guard runtime.version == version else {
            throw Kapitsa.Failure(errorDescription: "The download says it is Splash \(runtime.version), not \(version), so it wasn’t installed.")
        }
        let env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "PYTHONDONTWRITEBYTECODE": "1"]
        let help = try Kapitsa.runSync(runtime.python.path, ["-s", "-u", runtime.launcher.path, "--help"], env: env, timeout: 120)
        guard help.code == 0 else {
            throw Kapitsa.Failure(errorDescription: "Splash \(version) doesn’t start on this Mac, so it wasn’t installed.")
        }
    }

    /// Room for the download and the engine copied out of it, which is about two and a half times its size.
    private static func roomCheck(_ imageBytes: Int64) throws {
        guard imageBytes > 0,
              let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
              free > 0 else { return }
        let needed = imageBytes * 4
        if free < needed {
            let format = ByteCountFormatter()
            throw Kapitsa.Failure(errorDescription: "Installing Splash needs about \(format.string(fromByteCount: needed)) free, and this Mac has \(format.string(fromByteCount: free)).")
        }
    }

    /// Points `current` at a version folder in one step: a new link renamed over the old one.
    private static func point(at name: String) throws {
        let link = folder.appendingPathComponent(".current-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: name)
        guard rename(link.path, current.path) == 0 else {
            let words = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: link)
            throw Kapitsa.Failure(errorDescription: "Splash couldn’t be switched to the new version: \(words).")
        }
    }

    /// Deletes versions other than the one in use, and installs left unfinished, unless something runs from them.
    static func prune() {
        let fm = FileManager.default
        let keep = installed?.lastPathComponent
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name != "current" && name != keep {
            let url = folder.appendingPathComponent(name)
            if name.hasPrefix(".current-") { try? fm.removeItem(at: url); continue }
            if name.hasPrefix(".install-") {
                // Another install may be running; one left by a quit is over an hour old.
                let age = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow } ?? 0
                if age > 3600 { try? fm.removeItem(at: url) }
                continue
            }
            guard !SplashUpdater.processRunning(under: url.resolvingSymlinksInPath().path) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: Removing

    /// Removes the engine Nearloop installed. Splash's models and settings stay.
    static func remove() throws {
        let path = folder.resolvingSymlinksInPath().path
        if SplashUpdater.processRunning(under: path) {
            throw Kapitsa.Failure(errorDescription: "Splash is running. Stop its model first.")
        }
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    /// The space the engine takes.
    static var bytesOnDisk: Int64 {
        guard let installed else { return 0 }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        let walk = FileManager.default.enumerator(at: installed, includingPropertiesForKeys: keys)
        while let url = walk?.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

/// Installing and removing Nearloop's own Splash engine, for Discover › Splash and Settings › Engine. One install
/// runs at a time, and not while Splash is being updated.
@MainActor
final class SplashEngineInstaller: ObservableObject {
    static let shared = SplashEngineInstaller()

    /// Splash's latest release, once read.
    @Published private(set) var release: SplashUpdate.Release?
    /// Why this Mac can't run that release; nil when it can.
    @Published private(set) var unmet: String?
    /// The page of a Splash build that runs on this Mac's GPU when Splash's own doesn't (`SplashPort`).
    @Published private(set) var port: URL?
    @Published private(set) var looking = false
    @Published private(set) var working = false
    @Published private(set) var step = ""
    /// The fraction downloaded, while downloading.
    @Published private(set) var fraction: Double?
    /// Why the last install or removal failed.
    @Published private(set) var problem: String?
    /// Counts finished installs and removals, for views to look for Splash again.
    @Published private(set) var changes = 0

    private var task: Task<Void, Never>?

    /// Reads Splash's latest release and whether this Mac can run it.
    func prepare() async {
        guard release == nil, !looking else { return }
        looking = true
        defer { looking = false }
        do {
            let latest = try await SplashUpdate.latest()
            if let why = await SplashInstall.systemUnmet(latest) {
                unmet = why
            } else if let why = SplashInstall.gpuUnmet(required: await SplashInstall.requiredGPUFamily(of: latest), version: latest.version) {
                unmet = why
                port = await SplashPort.runsHere() ? SplashPort.page : nil
            }
            release = latest
            if latest.image == nil { problem = "Splash \(latest.version) publishes no signed app download, so Nearloop can’t install it." }
        } catch {
            problem = "Couldn’t read Splash’s latest release: \(error.localizedDescription)"
        }
    }

    func install() {
        guard !working, !SplashUpdater.shared.updating else { return }
        working = true
        problem = nil
        step = "Starting…"
        fraction = nil
        task = Task {
            do {
                if release == nil { problem = nil; await prepare() }
                guard let release else { throw Kapitsa.Failure(errorDescription: problem ?? "Splash’s latest release couldn’t be read.") }
                _ = try await SplashInstall.install(release) { words, fraction in
                    Task { @MainActor in
                        let installer = SplashEngineInstaller.shared
                        guard installer.working else { return }
                        installer.step = words
                        installer.fraction = fraction
                    }
                }
                problem = nil
            } catch is CancellationError {
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
            working = false
            step = ""
            fraction = nil
            await settle()
        }
    }

    func cancel() { task?.cancel() }

    /// Removes the engine Nearloop installed, unless a Splash model is loaded.
    func remove() {
        guard !working else { return }
        let server = ServerController.shared
        if server.engine == .splash, server.running { problem = "A Splash model is loaded. Stop it first."; return }
        working = true
        problem = nil
        step = "Removing…"
        Task {
            do { try await Task.detached { try SplashInstall.remove() }.value } catch { problem = error.localizedDescription }
            working = false
            step = ""
            await settle()
        }
    }

    /// Looks for Splash again everywhere Nearloop shows it, after another Splash folder was picked.
    func rescan() async { await settle() }

    /// Looks for Splash again everywhere Nearloop shows it.
    private func settle() async {
        await SplashUpdater.shared.look()
        if SplashUpdater.shared.runtime != nil { await SplashUpdater.shared.checkNow() }
        changes += 1
        await AppStore.shared.scan()
    }
}

/// The Install Splash Engine button, its progress and Cancel, or why this Mac can't run Splash.
struct SplashInstallControls: View {
    @ObservedObject private var installer = SplashEngineInstaller.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if installer.working {
                HStack(spacing: 10) {
                    if let fraction = installer.fraction {
                        ProgressView(value: fraction).frame(maxWidth: 220)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(installer.step).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if installer.step != "Removing…" { Button("Cancel") { installer.cancel() } }
                }
            } else if let unmet = installer.unmet {
                Label(unmet, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if let port = installer.port {
                    Text("The unofficial M1/M2 build of Splash runs on this Mac. Install it with its own installer and Nearloop finds it, or choose its folder in Settings › Engine.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Link("Open the M1/M2 Build’s Page", destination: port)
                }
            } else {
                HStack(spacing: 10) {
                    Button(title) { installer.install() }
                        .buttonStyle(.borderedProminent)
                        .disabled(installer.looking || installer.release?.image == nil && installer.release != nil)
                    if installer.looking { ProgressView().controlSize(.small) }
                }
            }
            if let problem = installer.problem, !installer.working {
                Text(problem).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await installer.prepare() }
    }

    private var title: String {
        guard let release = installer.release, let image = release.image, image.size > 0 else { return "Install Splash Engine" }
        return "Install Splash \(release.version) (\(ByteCountFormatter.string(fromByteCount: image.size, countStyle: .file)))"
    }
}
