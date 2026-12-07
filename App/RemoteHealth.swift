import Foundation
import IOKit.ps

/// This Mac's power: whether it has a battery, its charge, and whether it runs on it now.
struct MacPower: Equatable {
    var hasBattery = false
    var percent = 100
    var charging = false
    var onBattery = false

    static func read() -> MacPower {
        var power = MacPower()
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return power }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            power.hasBattery = true
            if let current = description[kIOPSCurrentCapacityKey] as? Int, let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                power.percent = min(100, max(0, current * 100 / maximum))
            }
            power.charging = description[kIOPSIsChargingKey] as? Bool ?? false
            power.onBattery = description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
        }
        return power
    }

    var summary: String {
        guard hasBattery else { return "On power" }
        return "Battery \(percent)%" + (charging ? ", charging" : onBattery ? ", on battery" : ", plugged in")
    }
}

/// Something about this Mac a person using Remote Chat from afar should know: it may sleep, it is short of memory
/// or disk, it is hot. `attention` ones are shown first and in orange.
struct RemoteNotice: Equatable {
    let text: String
    let attention: Bool
}

extension RemoteAccess {
    /// Free space on the startup disk, in GB, where downloads, chats and Splash's SSD cache go.
    nonisolated static func startupFreeGB() -> Double? {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { Double($0) / 1_000_000_000 }
    }

    /// Whether keep-awake was asked for now: always, or for a while that hasn't ended.
    var awakeAsked: Bool { keepAwake || (awakeUntil.map { $0 > Date() } ?? false) }

    /// Why keep-awake, though asked for, doesn't hold now (battery rules), or nil.
    var awakeBlocked: String? {
        guard awakeAsked, power.hasBattery, power.onBattery else { return nil }
        if awakeOnlyOnPower { return "This Mac is on battery, and keep-awake waits until it is plugged in." }
        if awakeBatteryFloor > 0, power.percent <= awakeBatteryFloor {
            return "The battery is at \(power.percent)%, below the \(awakeBatteryFloor)% where keep-awake stops."
        }
        return nil
    }

    /// What needs attention on this Mac for Remote Chat, most pressing first.
    func notices() -> [RemoteNotice] {
        var notices: [RemoteNotice] = []
        guard listening != nil else { return notices }
        if let blocked = awakeBlocked {
            notices.append(.init(text: blocked + " It may sleep when idle, and devices can’t reach it while it sleeps.", attention: true))
        } else if !awakeAsked {
            notices.append(.init(text: "Keep awake is off: this Mac may sleep when idle, and devices can’t reach it while it sleeps.", attention: true))
        } else if power.hasBattery, power.onBattery {
            if awakeBatteryFloor > 0, power.percent <= awakeBatteryFloor + 10 {
                notices.append(.init(text: "Battery at \(power.percent)% and not charging: keep-awake stops at \(awakeBatteryFloor)%.", attention: true))
            } else if awakeBatteryFloor == 0, power.percent <= 15 {
                notices.append(.init(text: "Battery at \(power.percent)% and not charging.", attention: true))
            }
        }
        if power.hasBattery, awakeAsked, awakeBlocked == nil {
            notices.append(.init(text: "Closing the lid puts this Mac to sleep, unless it is plugged in with an external display.", attention: false))
        }
        let pressure = SystemMemory.pressure()
        if pressure >= 4 {
            notices.append(.init(text: "Memory is critically short on this Mac. Unload the model or close apps there.", attention: true))
        } else if pressure >= 2 {
            notices.append(.init(text: "Memory is under pressure on this Mac, so answers may slow down.", attention: true))
        }
        switch ProcessInfo.processInfo.thermalState {
        case .critical: notices.append(.init(text: "This Mac is very hot and has slowed down a lot.", attention: true))
        case .serious: notices.append(.init(text: "This Mac is hot and has slowed down.", attention: true))
        default: break
        }
        // With Wi‑Fi Only chosen, unencrypted is the choice made (Remote Chat says so where it is chosen); with both,
        // a device that skipped Tailscale is worth a word.
        let unencrypted = devices.filter { $0.lastLink == RemoteLink.network.rawValue }.map(\.name)
        if !unencrypted.isEmpty, network == .both {
            notices.append(.init(text: "\(unencrypted.joined(separator: ", ")) last connected over the local network without encryption. Use the Tailscale address, or choose Tailscale under Connect Over.", attention: true))
        }
        if let free = Self.startupFreeGB(), free < 10 {
            notices.append(.init(text: String(format: "Only %.0f GB free on this Mac’s startup disk: downloads and the engine’s SSD cache need room.", free), attention: true))
        }
        if let until = awakeUntil, until > Date(), !keepAwake {
            notices.append(.init(text: "Keep awake ends at \(until.formatted(date: .omitted, time: .shortened))" + (awakeSetBy.map { ", as \($0) asked." } ?? "."), attention: false))
        }
        return notices.sorted { $0.attention && !$1.attention }
    }

    /// The status a device shows, as the options allow.
    func statusJSON() -> [String: Any] {
        var out: [String: Any] = [
            "controls": ["awake": devicesControlAwake, "unload": devicesUnload],
            "awake": [
                "mode": keepAwake ? "always" : awakeAsked ? "until" : "off",
                "until": (awakeUntil.map { $0.timeIntervalSince1970 }) as Any,
                "held": awakeHeld,
            ] as [String: Any],
        ]
        if shareStatus {
            var status: [String: Any] = [
                "memoryFreeGB": SystemMemory.availableGB(), "memoryTotalGB": SystemMemory.totalGB,
                "power": power.summary,
            ]
            if power.hasBattery { status["battery"] = ["percent": power.percent, "charging": power.charging, "onBattery": power.onBattery] }
            if let free = Self.startupFreeGB() { status["diskFreeGB"] = free }
            out["status"] = status
        }
        if warnDevices { out["notices"] = notices().map { ["text": $0.text, "attention": $0.attention] } }
        return out
    }
}
