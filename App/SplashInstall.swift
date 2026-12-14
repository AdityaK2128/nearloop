import Foundation
import SwiftUI

/// Splash's engine as Nearloop installs it, for a Mac with neither the Splash app nor Homebrew's Splash. It's the
/// standalone engine every Splash release publishes, which Homebrew's formula and Splash's own installer install too.
/// It goes in Application Support/Nearloop/Splash/<archive name>, with `current` pointing at the version in use.
/// An install is checked against the release's own checksum before anything is unpacked. The unpacked engine must
/// say it is that version and must start (`splash --help`) before `current` moves to it. A failed or cancelled
/// install leaves the version in use as it was. Older versions are deleted once nothing runs from them.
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

    /// Why this Mac can't run `release`; nil when it can or the feed doesn't say.
    static func unmet(_ release: SplashUpdate.Release) async -> String? {
        guard let feed = release.appcast, let (data, response) = try? await URLSession.shared.data(from: feed) else { return nil }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { return nil }
        return unmet(minimum: minimumSystem(inAppcast: String(decoding: data, as: UTF8.self), version: release.version),
                     version: release.version)
    }

    // MARK: Installing

    /// Installs `release`'s engine and makes it the one in use. `step` names each stage, with the fraction done
    /// while downloading. Cancelling the calling task stops it and leaves the engine in use as it was.
    static func install(_ release: SplashUpdate.Release, step: @escaping @Sendable (String, Double?) -> Void) async throws -> Splash.Runtime {
        guard let archive = release.archive else {
            throw Kapitsa.Failure(errorDescription: "Splash \(release.version) has no engine for Apple silicon to install.")
        }
        guard release.archiveSum != nil || release.sums != nil else {
            throw Kapitsa.Failure(errorDescription: "Splash \(release.version) publishes no checksum for its engine, so it wasn’t installed.")
        }
        if let why = await unmet(release) { throw Kapitsa.Failure(errorDescription: why) }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try roomCheck(archive.size)

        // Downloaded and unpacked beside the versions, on their volume, so the finished folder moves into place whole.
        let work = folder.appendingPathComponent(".install-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        step("Downloading Splash \(release.version)…", 0)
        let file = try await FileDownload.run(archive.url, to: work.appendingPathComponent(archive.name)) { fraction in
            step("Downloading Splash \(release.version)…", fraction)
        }
        try Task.checkCancellation()

        step("Checking the download…", nil)
        let expected = try await checksum(for: archive.name, release: release)
        guard try SplashUpdate.sha256(of: file) == expected else {
            throw Kapitsa.Failure(errorDescription: "The download doesn’t match Splash’s published checksum, so it wasn’t installed.")
        }
        try Task.checkCancellation()

        step("Unpacking…", nil)
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let tar = try Kapitsa.runSync("/usr/bin/tar", ["-xzf", file.path, "-C", unpacked.path], timeout: 600)
        guard tar.code == 0 else { throw Kapitsa.Failure(errorDescription: "The download couldn’t be unpacked. Try again.") }
        try? fm.removeItem(at: file)
        let name = String(archive.name.dropLast(".tar.gz".count))
        let candidate = unpacked.appendingPathComponent(name, isDirectory: true)
        try check(candidate, version: release.version)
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

    /// The archive's SHA-256 as the release publishes it: the .sha256 file beside it, else SHA256SUMS.
    private static func checksum(for name: String, release: SplashUpdate.Release) async throws -> String {
        for list in [release.archiveSum, release.sums].compactMap({ $0 }) {
            let (data, response) = try await URLSession.shared.data(from: list)
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { continue }
            let text = String(decoding: data, as: UTF8.self)
            if let sum = SplashUpdate.checksum(in: text, for: name) { return sum }
            // A .sha256 file may hold the hash alone.
            let first = text.split(whereSeparator: { $0 == " " || $0.isNewline }).first.map(String.init) ?? ""
            if list == release.archiveSum, first.count == 64, first.allSatisfy(\.isHexDigit) { return first.lowercased() }
        }
        throw Kapitsa.Failure(errorDescription: "Splash’s checksum for its engine couldn’t be read, so it wasn’t installed.")
    }

    /// The unpacked engine must be a whole runtime of `version` that starts.
    static func check(_ candidate: URL, version: String) throws {
        guard let runtime = Splash.runtime(at: candidate) else {
            throw Kapitsa.Failure(errorDescription: "The download isn’t a Splash engine Nearloop can use, so it wasn’t installed.")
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

    /// Room for the download and the unpacked engine, which is about three times its size.
    private static func roomCheck(_ archiveBytes: Int64) throws {
        guard archiveBytes > 0,
              let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
              free > 0 else { return }
        let needed = archiveBytes * 5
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
            unmet = await SplashInstall.unmet(latest)
            release = latest
            if latest.archive == nil { problem = "Splash \(latest.version) has no engine for Apple silicon to install." }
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
            } else {
                HStack(spacing: 10) {
                    Button(title) { installer.install() }
                        .buttonStyle(.borderedProminent)
                        .disabled(installer.looking || installer.release?.archive == nil && installer.release != nil)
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
        guard let release = installer.release, let archive = release.archive, archive.size > 0 else { return "Install Splash Engine" }
        return "Install Splash \(release.version) (\(ByteCountFormatter.string(fromByteCount: archive.size, countStyle: .file)))"
    }
}
