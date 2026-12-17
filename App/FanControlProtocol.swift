import Foundation

/// What Nearloop asks its fan helper (FanHelper/, a launch daemon that runs as root, since only root may change the
/// fans). The helper keeps the fans at the asked speed only while Nearloop stays connected: when Nearloop quits,
/// crashes or disconnects, it gives the fans back to macOS.
@objc protocol FanControlProtocol {
    /// The helper's version, so Nearloop knows it speaks the same protocol.
    func version(reply: @escaping (Int) -> Void)
    /// Runs every fan at `share` of its own range (0 its minimum, 1 its maximum). Replies nil, or what went wrong.
    func setManual(share: Double, reply: @escaping (String?) -> Void)
    /// Gives the fans back to macOS. Replies nil, or what went wrong.
    func setAutomatic(reply: @escaping (String?) -> Void)
}

enum FanControlService {
    static let version = 1
    /// The launch daemon's label and Mach service: the app's bundle identifier with ".fans".
    static func label(appIdentifier: String) -> String { appIdentifier + ".fans" }
    static func plistName(appIdentifier: String) -> String { label(appIdentifier: appIdentifier) + ".plist" }
    static let executable = "nearloop-fans"
}
