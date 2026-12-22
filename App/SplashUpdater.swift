import AppKit
import Foundation

/// Keeps Splash, the optional second engine, up to date for everyone who has it, without a visit to Settings.
/// At launch and once a day it asks GitHub for Splash's latest release (`SplashUpdate.check`). With Keep Splash Up to
/// Date on (the default) a newer one is installed by itself the moment Splash is idle: no Splash model loaded, no
/// Splash process running, no Splash download in progress and the Splash app closed; Home says so afterwards. With
/// it off, or while Splash is busy, or when an install fails, Home shows the release with an Update button instead.
/// Settings › Engine › Splash shows and drives the same state, so one update runs at a time.
@MainActor
final class SplashUpdater: ObservableObject {
    static let shared = SplashUpdater()

    /// The Splash this Mac uses; nil when it has none (then nothing is checked or shown).
    @Published private(set) var runtime: Splash.Runtime?
    @Published private(set) var families: [(name: String, context: Int)] = []
    /// The options this Splash's serve takes (`Splash.serveOptions`), so a control is offered only when it works.
    @Published private(set) var options: Set<String> = []
    /// The defaults its serve's help names, by option ("--idle-release": "10m").
    @Published private(set) var optionDefaults: [String: String] = [:]
    /// The families whose models can keep their context in 4 bits, as its report lists them.
    @Published private(set) var fourBitKVFamilies: [String] = []
    /// Why its engine can't run on this Mac, in its own words (`Splash.deviceProblem`).
    @Published private(set) var deviceProblem: String?
    /// It gave no answer in time, so whether it runs here isn't known (`Splash.silent`).
    @Published private(set) var silent = false
    /// Whether the first look for Splash has finished.
    @Published private(set) var looked = false
    @Published private(set) var check: SplashUpdate.Check?
    @Published private(set) var checking = false
    @Published private(set) var updating = false
    @Published private(set) var step = ""
    /// What the last update said: "Updated to 1.7.8", or why it failed.
    @Published private(set) var result: String?
    /// Whether that update was started by Keep Splash Up to Date rather than by a click.
    @Published private(set) var automatic = false

    private var started = false
    private static let lastCheckKey = "splashUpdateLastCheck"
    /// A version whose automatic install failed: not tried again by itself, so a broken release isn't downloaded
    /// over and over; the Update button still works.
    private static let failedKey = "splashUpdateFailedVersion"
    private static let dismissedKey = "splashUpdateDismissedVersion"

    var available: SplashUpdate.Release? {
        if case .available(let release) = check { return release }
        return nil
    }

    /// The release Home offers: one newer than this Splash that the user hasn't set aside with Not Now.
    var offered: SplashUpdate.Release? {
        guard let release = available, release.version != UserDefaults.standard.string(forKey: Self.dismissedKey) else { return nil }
        return release
    }

    var failed: Bool { result.map(Self.isFailure) ?? false }
    nonisolated static func isFailure(_ words: String) -> Bool { words.hasPrefix("Update failed") }

    // MARK: Running

    /// Called once at launch: looks for Splash, checks after the launch has settled (a model that loads at start
    /// goes first), then every quarter hour installs a waiting update once Splash is idle and checks again when a
    /// day has passed.
    func start() {
        guard !started else { return }
        started = true
        Task {
            await look()
            try? await Task.sleep(for: .seconds(45))
            if Prefs.checkForUpdates || Prefs.keepSplashUpdated { await checkNow() }
            while true {
                await installIfIdle()
                try? await Task.sleep(for: .seconds(15 * 60))
                let last = UserDefaults.standard.double(forKey: Self.lastCheckKey)
                if Prefs.checkForUpdates || Prefs.keepSplashUpdated, Date().timeIntervalSince1970 - last > 24 * 3600 {
                    await look()
                    await checkNow()
                }
            }
        }
    }

    /// Finds the Splash in use and the families it serves, off the main thread.
    func look() async {
        let (found, served, takes, defaults, fourBit, noAnswer, refusal) = await Task.detached {
            () -> (Splash.Runtime?, [(name: String, context: Int)], Set<String>, [String: String], [String], Bool, String?) in
            guard let runtime = Splash.findRuntime() else { return (nil, [], [], [:], [], false, nil) }
            let report = Splash.families(of: runtime)
            let served = report.map { (name: $0.key, context: $0.value.contextTokens) }
            let fourBit = report.filter { $0.value.kvFormats.contains(Splash.fourBitKV) }.map(\.key).sorted()
            return (runtime, served.sorted { $0.name < $1.name }, Splash.serveOptions(of: runtime), Splash.serveDefaults(of: runtime), fourBit,
                    report.isEmpty && Splash.silent(runtime), Splash.deviceProblem(of: runtime))
        }.value
        // What was learned about updates was about another Splash.
        if found != runtime { check = nil }
        runtime = found
        families = served
        options = takes
        optionDefaults = defaults
        fourBitKVFamilies = fourBit
        silent = noAnswer
        deviceProblem = refusal
        looked = true
    }

    /// Asks GitHub whether a newer Splash is out. An error from an automatic check is kept quiet on Home.
    func checkNow() async {
        guard let runtime, !checking, !updating else { return }
        checking = true
        let answer = await SplashUpdate.check(runtime)
        checking = false
        check = answer
        if case .unknown = answer {} else { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckKey) }
    }

    /// A click on Check for Updates: clears the last outcome first.
    func recheck() {
        result = nil
        check = nil
        Task { await look(); await checkNow() }
    }

    /// Installs the release found, now. `automatic` is for Keep Splash Up to Date.
    func update(automatic: Bool = false) {
        guard let runtime, let release = available, !updating, !SplashEngineInstaller.shared.working else { return }
        updating = true
        self.automatic = automatic
        result = nil
        step = "Starting…"
        Task {
            let outcome: String
            do {
                outcome = try await Task.detached {
                    try await SplashUpdate.update(runtime, to: release) { words in Task { @MainActor in SplashUpdater.shared.step = words } }
                }.value
            } catch {
                outcome = "Update failed: \(error.localizedDescription)"
            }
            if automatic, Self.isFailure(outcome) { UserDefaults.standard.set(release.version, forKey: Self.failedKey) }
            updating = false
            step = ""
            result = outcome
            await look()
            if let runtime = self.runtime, !Updater.isNewer(release.version, than: runtime.version) {
                check = .upToDate("Up to date: \(runtime.version)")
            }
            await AppStore.shared.scan()
        }
    }

    /// Home's Not Now: this release isn't offered again; a later one is.
    func dismiss() {
        if let release = available { UserDefaults.standard.set(release.version, forKey: Self.dismissedKey) }
        if !updating, !failed { result = nil }
    }

    /// Home's Done on the note an update left.
    func clearResult() { result = nil }

    /// Keep Splash Up to Date: installs a waiting release when nothing is using Splash.
    private func installIfIdle() async {
        guard let runtime, let release = available, !updating,
              Self.installsByItself(keep: Prefs.keepSplashUpdated, release: release.version,
                                    failed: UserDefaults.standard.string(forKey: Self.failedKey),
                                    install: SplashUpdate.install(of: runtime), busy: nil) else { return }
        let busy = await busyReason(runtime)
        guard Self.installsByItself(keep: Prefs.keepSplashUpdated, release: release.version,
                                    failed: UserDefaults.standard.string(forKey: Self.failedKey),
                                    install: SplashUpdate.install(of: runtime), busy: busy), !updating else { return }
        update(automatic: true)
    }

    /// Whether a waiting release installs by itself: the setting is on, Nearloop knows how this Splash was installed,
    /// the release's automatic install hasn't failed before, and nothing is using Splash.
    nonisolated static func installsByItself(keep: Bool, release: String, failed: String?, install: SplashUpdate.Install, busy: String?) -> Bool {
        keep && install != .other && release != failed && busy == nil
    }

    /// Why Splash can't be updated by itself right now; nil when it is idle.
    func busyReason(_ runtime: Splash.Runtime) async -> String? {
        let server = ServerController.shared
        if server.engine == .splash, server.running { return "a Splash model is loaded" }
        if SplashDownloads.shared.jobs.values.contains(where: \.busy) { return "a Splash model is downloading" }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: SplashUpdate.appIdentifier).isEmpty {
            return "the Splash app is open"
        }
        let root = runtime.root.resolvingSymlinksInPath().path
        let inUse = await Task.detached { Self.processRunning(under: root) }.value
        return inUse ? "Splash is running" : nil
    }

    /// Whether a process was started from the runtime's folder (a server, a benchmark, a download, a terminal's).
    nonisolated static func processRunning(under root: String) -> Bool {
        guard let out = try? Kapitsa.runSync("/usr/bin/pgrep", ["-f", root + "/"], timeout: 10) else { return false }
        return out.code == 0 && !out.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
