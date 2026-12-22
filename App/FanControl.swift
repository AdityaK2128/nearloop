import AppKit
import ServiceManagement

extension Prefs {
    /// Fans: macOS's (false, the default) or a speed Nearloop sets (true).
    static var fansManual: Bool {
        get { defaults.bool(forKey: "fansManual") }
        set { defaults.set(newValue, forKey: "fansManual") }
    }
    /// Home's System section: whether it shows the temperatures and the fans.
    static let showTemperaturesKey = "systemShowTemperatures", showFansKey = "systemShowFans"

    /// Whether Nearloop watches this Mac at all (Home's System section). Off, nothing is read.
    static let macMonitoringKey = "macMonitoring"

    /// Turns the System section and its readings on or off. Off also gives the fans back to macOS, since the
    /// controls for a manual speed go with it.
    @MainActor
    static func setMacMonitoring(_ on: Bool) {
        if !on, FanControl.shared.manual { FanControl.shared.setManual(false) }
        defaults.set(on, forKey: macMonitoringKey)
    }

    /// The manual speed, as a share of each fan's range (0 its minimum, 1 its maximum).
    static var fansShare: Double {
        get { defaults.object(forKey: "fansShare") == nil ? 0.5 : min(1, max(0, defaults.double(forKey: "fansShare"))) }
        set { defaults.set(min(1, max(0, newValue)), forKey: "fansShare") }
    }
}

/// Manual fan speeds through Nearloop's fan helper, a launch daemon in the app's bundle (FanHelper/). Auto is macOS's
/// own fan control, which Nearloop doesn't touch. Manual registers the helper (macOS asks once for approval in System
/// Settings ▸ Login Items) and keeps a connection to it: the fans keep the speed only while Nearloop is connected,
/// so they go back to macOS when Nearloop quits or crashes, and while the Mac sleeps.
@MainActor
final class FanControl: ObservableObject {
    static let shared = FanControl()

    @Published private(set) var manual = Prefs.fansManual
    @Published var share = Prefs.fansShare
    /// macOS waits for the user to allow the helper in System Settings.
    @Published private(set) var needsApproval = false
    @Published private(set) var problem: String?
    @Published private(set) var busy = false

    private var connection: NSXPCConnection?
    private var approvalWatch: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private let appIdentifier = Bundle.main.bundleIdentifier
    /// Connects to the tests' own helper, in place of registering and reaching the real one.
    private let testHelper: (() -> NSXPCConnection)?

    private var service: SMAppService? {
        appIdentifier.map { SMAppService.daemon(plistName: FanControlService.plistName(appIdentifier: $0)) }
    }

    init(testHelper: (() -> NSXPCConnection)? = nil) {
        self.testHelper = testHelper
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.manual else { return }
                Task { try? await Task.sleep(for: .seconds(3)); self.apply() }
            }
        })
    }

    /// At launch: a manual speed chosen before is set again.
    func resume() {
        if manual { apply() }
    }

    func setManual(_ on: Bool) {
        manual = on
        Prefs.fansManual = on
        problem = nil
        SystemMonitor.shared.burst()
        if on { apply() } else { giveBack() }
    }

    func setShare(_ value: Double) {
        share = min(1, max(0, value))
        Prefs.fansShare = share
        SystemMonitor.shared.burst()
        if manual { apply() }
    }

    /// Registers the helper if it isn't yet, waits for approval if macOS asks for it, then sets the speed.
    func apply() {
        guard manual, registered() else { return }
        busy = true
        let share = self.share
        helper { error in
            self.busy = false
            self.problem = error.map { "The fan helper isn’t answering: \($0.localizedDescription)" }
        }?.setManual(share: share) { failure in
            Task { @MainActor in
                self.busy = false
                self.problem = failure
            }
        }
    }

    /// Whether macOS runs the helper, after registering it if it wasn't; says why not, or waits for the approval.
    private func registered() -> Bool {
        if testHelper != nil { return true }
        guard let service else { return false }
        if service.status != .enabled {
            do { try service.register() } catch {
                if service.status != .requiresApproval {
                    problem = "Nearloop couldn’t add its fan helper: \(error.localizedDescription)"
                    return false
                }
            }
        }
        switch service.status {
        case .enabled:
            needsApproval = false
            return true
        case .requiresApproval:
            needsApproval = true
            watchApproval()
            return false
        default:
            problem = "macOS didn’t add Nearloop’s fan helper."
            return false
        }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    /// Removes the helper; the fans are macOS's again.
    func removeHelper() {
        setManual(false)
        try? service?.unregister()
        needsApproval = false
    }

    /// Asks the helper to give the fans back to macOS, then lets go of it (which does the same if the ask fails).
    private func giveBack() {
        approvalWatch?.cancel()
        needsApproval = false
        guard let connection else { return }
        (connection.remoteObjectProxyWithErrorHandler { _ in } as? FanControlProtocol)?.setAutomatic { [weak self] _ in
            // A helper still busy with an earlier speed answers late, and Manual may have been chosen again since, on
            // this same connection: letting go of it then would give the fans back to macOS.
            Task { @MainActor in
                guard let self, !self.manual else { return }
                self.release()
            }
        }
    }

    /// Lets go of the helper, which gives the fans back to macOS; the choice stays for the next apply.
    private func release() {
        connection?.invalidate()
        connection = nil
    }

    private func helper(onError: @escaping @MainActor (Error?) -> Void) -> FanControlProtocol? {
        if connection == nil, let connection = testHelper?() ?? appIdentifier.map({
            NSXPCConnection(machServiceName: FanControlService.label(appIdentifier: $0), options: .privileged)
        }) {
            connection.remoteObjectInterface = NSXPCInterface(with: FanControlProtocol.self)
            // By the time this is heard, a newer connection may hold the fans: that one stays.
            connection.invalidationHandler = { [weak self, weak connection] in
                Task { @MainActor in
                    guard let self, let connection, self.connection === connection else { return }
                    self.connection = nil
                }
            }
            // The helper stopped while it held the fans (and gave them back): set the speed again.
            connection.interruptionHandler = { [weak self] in
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    self?.apply()
                }
            }
            connection.resume()
            self.connection = connection
        }
        return connection?.remoteObjectProxyWithErrorHandler { error in
            Task { @MainActor in onError(error) }
        } as? FanControlProtocol
    }

    /// While macOS waits for approval, checks every two seconds and sets the speed once the helper is allowed.
    private func watchApproval() {
        guard approvalWatch == nil else { return }
        approvalWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.manual else { break }
                if self.service?.status == .enabled {
                    self.needsApproval = false
                    self.approvalWatch = nil
                    self.apply()
                    return
                }
            }
            self?.approvalWatch = nil
        }
    }
}
