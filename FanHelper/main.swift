import Foundation
import Security

/// Nearloop's fan helper: a launch daemon (it runs as root, which changing the fans needs) that macOS starts when
/// Nearloop asks for manual fan speeds. It answers only Nearloop: the app whose bundle it lives in, signed by the
/// same developer team as the helper itself. While Nearloop stays connected the fans keep the speed it asked for;
/// when it quits, crashes or disconnects, and when the helper is stopped, the fans go back to macOS.
final class Helper: NSObject, NSXPCListenerDelegate, FanControlProtocol {
    private let queue = DispatchQueue(label: "nearloop.fans")
    private let fans: FanWriter?
    private let requirement: String?
    private let listener: NSXPCListener
    private var connections = 0

    init?(appIdentifier: String) {
        fans = SMC().flatMap { FanWriter(smc: $0) }
        requirement = HelperTrust.ownTeam().flatMap { HelperTrust.requirement(appIdentifier: appIdentifier, team: $0) }
        listener = NSXPCListener(machServiceName: FanControlService.label(appIdentifier: appIdentifier))
        super.init()
        listener.delegate = self
    }

    func start() {
        // A helper that stopped while Nearloop held the fans left them in manual mode: give them back first.
        queue.sync { _ = fans?.automatic() }
        listener.resume()
        for signal in [SIGTERM, SIGINT, SIGHUP] {
            Foundation.signal(signal, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signal, queue: queue)
            source.setEventHandler { [weak self] in
                self?.fans?.automatic()
                exit(0)
            }
            source.resume()
            stoppers.append(source)
        }
        quitWhenIdle()
    }

    private var stoppers: [DispatchSourceSignal] = []

    /// launchd starts the helper again on the next request, so it doesn't stay running with no one connected.
    private func quitWhenIdle() {
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self else { return }
            if self.connections == 0 {
                self.fans?.automatic()
                exit(0)
            }
            self.quitWhenIdle()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: FanControlProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.connections = max(0, self.connections - 1)
                if self.connections == 0 { self.fans?.automatic() }
            }
        }
        queue.sync { connections += 1 }
        connection.resume()
        return true
    }

    func version(reply: @escaping (Int) -> Void) { reply(FanControlService.version) }

    func setManual(share: Double, reply: @escaping (String?) -> Void) {
        queue.async { [weak self] in
            guard let fans = self?.fans else { return reply("This Mac doesn’t report fans Nearloop can set.") }
            reply(fans.manual(share: share))
        }
    }

    func setAutomatic(reply: @escaping (String?) -> Void) {
        queue.async { [weak self] in reply(self?.fans?.automatic()) }
    }
}

// The executable sits in the app's Contents/MacOS, so the main bundle is Nearloop's.
guard let appIdentifier = Bundle.main.bundleIdentifier, let helper = Helper(appIdentifier: appIdentifier) else { exit(1) }
helper.start()
dispatchMain()
