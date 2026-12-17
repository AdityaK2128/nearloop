import Foundation

/// Home's System card: the readings it is built from, read the way the Mac gives them.
enum SystemMonitorTests {
    static let all: [Test] = [
        Test(name: "system: each core's load comes from its ticks since the last reading, wrapped counters included") {
            let idle = Int(CPU_STATE_IDLE), user = Int(CPU_STATE_USER)
            var before = [UInt32](repeating: 0, count: Int(CPU_STATE_MAX)), after = before
            before[user] = 100; before[idle] = 100
            after[user] = 175; after[idle] = 125
            try expectEqual(SystemSensors.loads(previous: [before], current: [after]), [0.75], "75 busy of 100")
            before[user] = UInt32.max - 9; after[user] = 10; after[idle] = 100
            try expectEqual(SystemSensors.loads(previous: [before], current: [after]), [1], "a wrapped counter counts 20 busy ticks")
            try expectEqual(SystemSensors.loads(previous: [after], current: [after]), [0], "no ticks: idle")
        },
        Test(name: "system: a temperature averages only plausible sensors, and none gives no temperature") {
            try expectEqual(SystemSensors.temperature([40, 50, 0, -1, 200]), 45, "zero, negative and absurd readings left out")
            try expectEqual(SystemSensors.temperature([0, 0]), nil, "no sensor reading")
        },
        Test(name: "system: the GPU's energy becomes watts in IOReport's own unit") {
            try expectEqual(GPUEnergy.watts(2_000_000_000, unit: "nJ", seconds: 2), 1, "nanojoules")
            try expectEqual(GPUEnergy.watts(3_000, unit: "mJ", seconds: 1), 3, "millijoules")
            try expectEqual(GPUEnergy.watts(5, unit: "bananas", seconds: 1), nil, "an unknown unit")
            try expectEqual(GPUEnergy.watts(5, unit: "J", seconds: 0), nil, "no time passed")
        },
        Test(name: "system: the SMC's call has its C layout, and key names round-trip") {
            try expectEqual(MemoryLayout<SMC.Message>.size, 80, "the driver's 80-byte struct")
            try expectEqual(SMC.name(SMC.code("PSTR")), "PSTR", "a key's name")
            try expectEqual(SMC.code("flt "), 0x666c_7420, "the float type")
        },
        Test(name: "system: a live reading on this Mac has its memory, and its CPU load once there are two") {
            let sensors = SystemSensors()
            let first = sensors.read()
            try expect(first.memoryTotalGB > 0 && first.memoryUsedGB > 0 && first.memoryUsedGB <= first.memoryTotalGB, "memory")
            try expect(first.cpu == nil, "no load from one reading")
            try await Task.sleep(for: .milliseconds(300))
            let second = sensors.read()
            try expect(second.cpu.map { (0...1).contains($0) } == true, "load between 0 and 1")
            if let gpu = second.gpu { try expect((0...1).contains(gpu), "GPU load between 0 and 1") }
            if let watts = second.totalPower { try expect(watts > 0 && watts < 2_000, "the Mac's power") }
            if let celsius = second.cpuTemperature { try expect(celsius > 10 && celsius < 130, "CPU temperature") }
        },
        Test(name: "system: the hover note says how long ago a moment was") {
            let now = Date()
            try expectEqual(MeterPanel.ago(now, from: now), "Now", "now")
            try expectEqual(MeterPanel.ago(now.addingTimeInterval(-14), from: now), "14 seconds ago", "earlier")
        },
    ]
}
