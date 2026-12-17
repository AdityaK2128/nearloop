import Foundation

/// The only code in Nearloop that writes to the SMC, and it writes fan keys alone: each fan's mode and target speed,
/// and Apple silicon's fan-test unlock. The order follows the Stats app's fan control (github.com/exelban/stats, MIT
/// licence, © Serhiy Mytrovtsiy): set a fan's mode to manual directly, which M5 and later Macs take; otherwise unlock
/// with Ftst, wait for macOS's thermal service to let go, and set it then. Speeds stay within each fan's own minimum
/// and maximum.
final class FanWriter {
    private let smc: SMC
    let count: Int
    /// Each fan's mode before Nearloop took it, put back when it gives the fans back to macOS.
    private var originalModes: [Int: UInt8] = [:]
    private lazy var lowerCaseModeKey = smc.value(named: "F0md") != nil

    init?(smc: SMC) {
        guard let count = smc.integer("FNum"), count > 0 else { return nil }
        self.smc = smc
        self.count = min(count, 10)
    }

    private func modeKey(_ fan: Int) -> String { lowerCaseModeKey ? "F\(fan)md" : "F\(fan)Md" }

    /// Fan keys only: a fan's mode or target, or the fan-test unlock.
    static func isFanKey(_ name: String) -> Bool {
        if name == "Ftst" { return true }
        let characters = Array(name)
        guard characters.count == 4, characters[0] == "F", characters[1].isNumber else { return false }
        return ["Md", "md", "Tg"].contains(String(characters[2...]))
    }

    private func write(_ name: String, _ bytes: [UInt8]) -> Bool {
        guard Self.isFanKey(name) else { return false }
        let code = SMC.code(name)
        guard let info = smc.info(code), Int(info.size) == bytes.count, bytes.count <= 32 else { return false }
        var message = SMC.Message()
        message.key = code
        message.command = SMC.Command.write.rawValue
        message.info = info
        withUnsafeMutableBytes(of: &message.bytes) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        return smc.call(message) != nil
    }

    private func write(_ name: String, _ bytes: [UInt8], attempts: Int, pause: useconds_t) -> Bool {
        for attempt in 0..<max(1, attempts) {
            if write(name, bytes) { return true }
            if attempt < attempts - 1 { usleep(pause) }
        }
        return false
    }

    private func mode(_ fan: Int) -> UInt8? { smc.value(named: modeKey(fan))?.bytes.first }

    private func takeControl(_ fan: Int) -> Bool {
        let key = modeKey(fan)
        guard let current = mode(fan) else { return false }
        if current == 1 { return true }
        if originalModes[fan] == nil { originalModes[fan] = current }
        if write(key, [1]) { return true }
        guard let unlock = smc.value(named: "Ftst")?.bytes.first else { return false }
        if unlock != 1 {
            guard write("Ftst", [1], attempts: 100, pause: 50_000) else { return false }
            sleep(3)
        }
        return write(key, [1], attempts: 300, pause: 100_000)
    }

    /// The speed a share of a fan's range is, never outside the range.
    static func rpm(share: Double, minimum: Float, maximum: Float) -> Float {
        let share = share.isFinite ? min(1, max(0, share)) : 0
        return minimum + Float(share) * (maximum - minimum)
    }

    /// Runs every fan at `share` of its own range. Nil, or what went wrong.
    func manual(share: Double) -> String? {
        for fan in 0..<count {
            guard let minimum = smc.float(named: "F\(fan)Mn"), let maximum = smc.float(named: "F\(fan)Mx"), maximum > minimum, minimum >= 0 else {
                return "Fan \(fan + 1) doesn’t report its range."
            }
            guard takeControl(fan) else { return "macOS didn’t hand over fan \(fan + 1)." }
            let target = Self.rpm(share: share, minimum: minimum, maximum: maximum)
            let bytes = withUnsafeBytes(of: target) { Array($0) }
            guard write("F\(fan)Tg", bytes, attempts: 10, pause: 50_000) else { return "Fan \(fan + 1) didn’t take its speed." }
        }
        return nil
    }

    /// Gives every fan back to macOS: the unlock undone, and any fan still in manual mode put back as it was.
    @discardableResult
    func automatic() -> String? {
        var failed: [Int] = []
        if smc.value(named: "Ftst")?.bytes.first == 1 { _ = write("Ftst", [0], attempts: 20, pause: 50_000) }
        for fan in 0..<count where mode(fan) == 1 {
            if !write(modeKey(fan), [originalModes[fan] ?? 0], attempts: 20, pause: 50_000) { failed.append(fan + 1) }
        }
        originalModes = [:]
        return failed.isEmpty ? nil : "Fan \(failed.map(String.init).joined(separator: ", ")) didn’t go back to macOS."
    }
}
