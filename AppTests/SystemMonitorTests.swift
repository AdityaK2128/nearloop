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
        Test(name: "system: each part's hottest sensor, under the temperatures") {
            try expectEqual(SystemSensors.hottest([40, 102, 0, 200]), 102, "highest plausible reading")
            try expectEqual(SystemSensors.hottest([]), nil, "no sensors")
            var reading = SystemSensors.Reading(memoryUsedGB: 1, memoryTotalGB: 2, pressure: 1, swapGB: 0)
            reading.cpuHottest = 102; reading.gpuHottest = 85
            try expectEqual(ThermalsCard.caption(reading, ago: nil), "Hottest sensor: CPU 102° · GPU 85°", "both")
            try expectEqual(ThermalsCard.caption(reading, ago: "14 seconds ago"), "14 seconds ago  ·  Hottest sensor: CPU 102° · GPU 85°", "hovered")
            reading.gpuHottest = nil
            try expectEqual(ThermalsCard.caption(reading, ago: nil), "Hottest sensor: CPU 102°", "only the CPU's")
            try expectEqual(ThermalsCard.caption(nil, ago: nil), "Averages of the CPU's and the GPU's sensors", "no readings yet")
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

extension SystemMonitorTests {
    static let cores: [Test] = [
        Test(name: "system: kinds of core take macOS's names, by count when that's unique, else by letter") {
            let pro = Dictionary(uniqueKeysWithValues: (0..<12).map { ($0, $0 < 6 ? "E" : "P") })
            let named = SystemSensors.coreKinds(clusters: pro, levels: [("Performance", 6), ("Efficiency", 6)])
            try expectEqual(named.map(\.name), ["Performance", "Efficiency"], "equal counts: by letter, fastest first")
            try expectEqual(named[0].cpus, Set(6..<12), "the P cluster's CPUs")
            // Super cores: whatever letters the device tree uses, the counts tell the kinds apart.
            let max = Dictionary(uniqueKeysWithValues: (0..<18).map { ($0, $0 < 12 ? "E" : "P") })
            let superCores = SystemSensors.coreKinds(clusters: max, levels: [("Super", 6), ("Performance", 12)])
            try expectEqual(superCores.map(\.name), ["Super", "Performance"], "6 super, 12 performance")
            try expectEqual(superCores[0].cpus, Set(12..<18), "the six fastest")
            try expectEqual(SystemSensors.coreKinds(clusters: [0: "X", 1: "X"], levels: []).map(\.name), ["X"], "nothing from macOS: its letter")
            try expectEqual(SystemSensors.coreKinds(clusters: [:], levels: [("Performance", 4)]).count, 0, "no device tree: none")
        },
        Test(name: "system: short core labels by first letter, whole names when two share one") {
            try expectEqual(SystemSensors.shortCoreLabels(["Super", "Performance", "Efficiency"]), ["S-cores", "P-cores", "E-cores"], "three kinds")
            try expectEqual(SystemSensors.shortCoreLabels(["Performance", "Power"]), ["Performance", "Power"], "same letter")
        },
        Test(name: "system: this Mac's kinds of core cover every CPU once") {
            let kinds = SystemSensors.coreKinds(clusters: SystemSensors.cpuClusters(), levels: SystemSensors.performanceLevels())
            guard !kinds.isEmpty else { return }
            let all = kinds.flatMap(\.cpus)
            try expectEqual(all.count, Set(all).count, "no CPU twice")
            try expectEqual(all.count, ProcessInfo.processInfo.processorCount, "every CPU")
            try expect(!SystemSensors.performanceLevels().isEmpty, "macOS names its kinds")
        },
    ]
}

extension SystemMonitorTests {
    static let thermals: [Test] = [
        Test(name: "system: a fan's share of its range, and stopped when it reads 0 RPM") {
            let fan = SystemSensors.Fan(rpm: 3_350, minimum: 1_350, maximum: 5_350)
            try expectEqual(fan.share, 0.5, "halfway")
            try expect(!fan.stopped, "spinning")
            let off = SystemSensors.Fan(rpm: 0, minimum: 1_350, maximum: 5_350)
            try expect(off.stopped && off.share == 0, "stopped")
            try expectEqual(SystemSensors.Fan(rpm: 9_000, minimum: 1_000, maximum: 5_000).share, 1, "above its maximum")
            try expectEqual(SystemSensors.Fan(rpm: 2_000, minimum: 2_000, maximum: 2_000).share, 0, "no range")
        },
        Test(name: "system: this Mac's fans, hottest sensor and power source read sensibly") {
            let sensors = SystemSensors()
            let reading = sensors.read()
            for fan in reading.fans {
                try expect(fan.minimum > 0 && fan.maximum > fan.minimum && fan.rpm >= 0, "a fan's range")
            }
            if let fans = SMC()?.integer(SystemSensors.fanCountKey) { try expectEqual(reading.fans.count, fans, "every fan the SMC lists") }
            if let hottest = reading.cpuHottest, let cpu = reading.cpuTemperature { try expect(hottest >= cpu, "the CPU's hottest is at least its average") }
            if let hottest = reading.gpuHottest, let gpu = reading.gpuTemperature { try expect(hottest >= gpu, "the GPU's hottest is at least its average") }
            if let watts = reading.adapterWatts { try expect(watts > 0, "an adapter's rating") }
        },
    ]
}

extension SystemMonitorTests {
    static let fanControl: [Test] = [
        Test(name: "fans: the helper writes fan keys alone") {
            for key in ["Ftst", "F0Md", "F1md", "F0Tg", "F9Tg"] { try expect(FanWriter.isFanKey(key), "\(key) is a fan key") }
            for key in ["F0Mn", "F0Mx", "F0Ac", "PSTR", "FNum", "Tp01", "FaMd", "F0M", "F0Mdx", "#KEY", ""] {
                try expect(!FanWriter.isFanKey(key), "\(key) isn't writable")
            }
        },
        Test(name: "fans: a manual speed stays within the fan's range, whatever share is asked") {
            try expectEqual(FanWriter.rpm(share: 0.5, minimum: 1_000, maximum: 5_000), 3_000, "halfway")
            try expectEqual(FanWriter.rpm(share: -3, minimum: 1_000, maximum: 5_000), 1_000, "never below the minimum")
            try expectEqual(FanWriter.rpm(share: 7, minimum: 1_000, maximum: 5_000), 5_000, "never above the maximum")
            try expectEqual(FanWriter.rpm(share: .nan, minimum: 1_000, maximum: 5_000), 1_000, "nonsense: the minimum")
        },
        Test(name: "fans: the helper answers only its own app signed by its own team") {
            try expectEqual(HelperTrust.requirement(appIdentifier: "com.example.app", team: "ABCDE12345"),
                            #"identifier "com.example.app" and anchor apple generic and certificate leaf[subject.OU] = "ABCDE12345""#, "the requirement")
            try expectEqual(HelperTrust.requirement(appIdentifier: #"x" or anchor apple"#, team: "ABCDE12345"), nil, "nothing slipped in")
            try expectEqual(HelperTrust.requirement(appIdentifier: "com.example.app", team: #"A" or true"#), nil, "nor through the team")
            try expectEqual(HelperTrust.requirement(appIdentifier: "", team: "ABCDE12345"), nil, "no identifier")
            try expectEqual(HelperTrust.requirement(appIdentifier: "com.example.app", team: ""), nil, "no team: answers no one")
        },
        Test(name: "fans: the daemon's label and plist come from the app's identifier") {
            try expectEqual(FanControlService.label(appIdentifier: "com.example.app"), "com.example.app.fans", "label")
            try expectEqual(FanControlService.plistName(appIdentifier: "com.example.app"), "com.example.app.fans.plist", "plist")
        },
        Test(name: "fans: Manual is off until chosen, and the speed share is kept within 0 and 1") {
            defer { ["fansManual", "fansShare"].forEach { Prefs.defaults.removeObject(forKey: $0) } }
            try expect(!Prefs.fansManual, "Auto by default: macOS runs the fans")
            try expectEqual(Prefs.fansShare, 0.5, "half by default")
            Prefs.fansShare = 3
            try expectEqual(Prefs.fansShare, 1, "clamped")
        },
    ]
}

extension SystemMonitorTests {
    static let display: [Test] = [
        Test(name: "system: a spinning fan turns faster with its fan, in a few steady speeds") {
            try expectEqual(SpinningFan.turnsPerSecond(share: 0), 0.6, "a fan at its minimum still turns")
            try expectEqual(SpinningFan.turnsPerSecond(share: 0.2), 0.6, "first quarter")
            try expectEqual(SpinningFan.turnsPerSecond(share: 0.24), SpinningFan.turnsPerSecond(share: 0.1), "drift within a quarter: no jump")
            try expectEqual(SpinningFan.turnsPerSecond(share: 0.5), 1.1, "half")
            try expectEqual(SpinningFan.turnsPerSecond(share: 1), 2.4, "top")
            try expectEqual(SpinningFan.turnsPerSecond(share: 5), 2.4, "never past the top")
        },
        Test(name: "system: readings every second, twice as often for a while after a fan change") {
            try expectEqual(SystemMonitor.interval, 1, "every second")
            try expect(SystemMonitor.burstInterval < SystemMonitor.interval, "faster after a change")
        },
        Test(name: "system: monitoring is on until turned off, and off gives the fans back to macOS") {
            defer { [Prefs.macMonitoringKey, "fansManual"].forEach { Prefs.defaults.removeObject(forKey: $0) } }
            try expect(Prefs.defaults.object(forKey: Prefs.macMonitoringKey) == nil, "nothing stored: on (AppStorage default true)")
            await MainActor.run { Prefs.setMacMonitoring(false) }
            try expect(!Prefs.defaults.bool(forKey: Prefs.macMonitoringKey), "off is kept")
            try expect(!Prefs.fansManual, "no manual speed without its controls")
            await MainActor.run { Prefs.setMacMonitoring(true) }
            try expect(Prefs.defaults.bool(forKey: Prefs.macMonitoringKey), "on again")
        },
        Test(name: "system: readings run only while something watches") {
            try await MainActor.run { try expect(SystemMonitor.shared.samples.isEmpty, "nothing read before Home is seen") }
            await MainActor.run { SystemMonitor.shared.watch() }
            try await Task.sleep(for: .milliseconds(2500))
            let read = await MainActor.run { SystemMonitor.shared.unwatch(); return SystemMonitor.shared.samples.count }
            try expect(read >= 1, "read while watched")
            try await Task.sleep(for: .milliseconds(1500))
            let after = await MainActor.run { SystemMonitor.shared.samples.count }
            try expectEqual(after, read, "nothing read once unwatched")
        },
        Test(name: "system: hidden fans aren't read") {
            try expect(SystemSensors().read(fans: false).fans.isEmpty, "no fan readings")
        },
        Test(name: "system: temperatures and fans show until hidden") {
            defer { [Prefs.showTemperaturesKey, Prefs.showFansKey].forEach { Prefs.defaults.removeObject(forKey: $0) } }
            try expect(Prefs.defaults.object(forKey: Prefs.showTemperaturesKey) == nil, "nothing stored: shown (AppStorage default true)")
            try expect(Prefs.showTemperaturesKey != Prefs.showFansKey, "each hides on its own")
        },
    ]
}
