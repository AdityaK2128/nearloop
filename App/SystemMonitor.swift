import Darwin
import Foundation
import IOKit
import IOKit.ps

/// Live readings of this Mac's CPU, GPU, memory, power and temperatures, for Home's System card. All of it is read
/// without an administrator's password: CPU load from the kernel, GPU load from its driver's statistics, the GPU's
/// energy from IOReport, and the Mac's power and temperatures from the System Management Controller, as apps such as
/// Stats read them. What a Mac or its macOS doesn't give is left out (nil), never guessed.
final class SystemSensors: @unchecked Sendable {
    struct Reading: Sendable, Equatable {
        /// Busy share of all cores, and of each kind of core the Mac has, fastest kind first, 0…1.
        var cpu: Double?
        var coreKinds: [CoreLoad] = []
        var gpu: Double?
        var memoryUsedGB: Double
        var memoryTotalGB: Double
        /// 1 normal, 2 warning, 4 critical (`SystemMemory.pressure`).
        var pressure: Int
        var swapGB: Double
        /// Watts drawn by the whole Mac, and by its GPU.
        var totalPower: Double?
        var gpuPower: Double?
        /// °C, averaged over the CPU's and the GPU's own sensors.
        var cpuTemperature: Double?
        var gpuTemperature: Double?
        /// The hottest of the CPU's sensors, and of the GPU's, °C.
        var cpuHottest: Double?
        var gpuHottest: Double?
        var fans: [Fan] = []
        /// Whether a Mac with a battery runs on it now (nil without a battery), and its adapter's rated watts.
        var onBattery: Bool?
        var adapterWatts: Int?
    }

    /// One fan: its speed now and the range the Mac runs it in, RPM. 0 is stopped, as Apple silicon does when cool.
    struct Fan: Sendable, Equatable {
        let rpm: Double, minimum: Double, maximum: Double
        var stopped: Bool { rpm < 1 }
        /// Where the speed sits between the fan's minimum and maximum, 0…1.
        var share: Double { stopped || maximum <= minimum ? 0 : max(0, min(1, (rpm - minimum) / (maximum - minimum))) }
    }

    /// One kind of core, named as macOS names it on this Mac (Performance and Efficiency, Super and Performance…).
    struct CoreLoad: Sendable, Equatable { let name: String; let load: Double }
    struct CoreKind: Equatable { let name: String; let cpus: Set<Int> }

    private var previousTicks: [[UInt32]]?
    private lazy var kinds: [CoreKind] = Self.coreKinds(clusters: Self.cpuClusters(), levels: Self.performanceLevels())
    private lazy var smc = SMC()
    private lazy var temperatureKeys: (cpu: [SMC.Key], gpu: [SMC.Key], power: SMC.Key?) = {
        guard let smc else { return ([], [], nil) }
        let keys = smc.floatKeys()
        let named = { (prefixes: [String]) in keys.filter { key in prefixes.contains { key.name.hasPrefix($0) } } }
        return (named(Self.cpuTemperaturePrefixes), named(Self.gpuTemperaturePrefixes), keys.first { $0.name == Self.systemPowerKey })
    }()
    private lazy var gpuEnergy = GPUEnergy()
    private lazy var fanCount: Int = smc?.integer(Self.fanCountKey) ?? 0
    static let fanCountKey = "FNum"

    /// The SMC's conventions on Apple silicon: temperatures of the CPU's cores, and of the GPU;
    /// the whole Mac's power in watts.
    static let cpuTemperaturePrefixes = ["Tp", "Te"]
    static let gpuTemperaturePrefixes = ["Tg"]
    static let systemPowerKey = "PSTR"

    /// One reading at a time: a new watch can start while the last one's reading is still under way.
    private let reading = NSLock()

    /// `fans`: whether to read the fans, which nothing needs while they're hidden.
    func read(fans: Bool = true) -> Reading {
        self.reading.lock()
        defer { self.reading.unlock() }
        var reading = Reading(memoryUsedGB: max(0, SystemMemory.totalGB - SystemMemory.availableGB()), memoryTotalGB: SystemMemory.totalGB,
                              pressure: SystemMemory.pressure(), swapGB: SystemMemory.swapUsedGB())
        if let ticks = Self.cpuTicks() {
            if let previousTicks, previousTicks.count == ticks.count {
                let loads = Self.loads(previous: previousTicks, current: ticks)
                reading.cpu = Self.mean(loads)
                reading.coreKinds = kinds.compactMap { kind in
                    Self.mean(loads.enumerated().filter { kind.cpus.contains($0.offset) }.map(\.element)).map { CoreLoad(name: kind.name, load: $0) }
                }
            }
            previousTicks = ticks
        }
        reading.gpu = Self.gpuUtilization()
        reading.gpuPower = gpuEnergy?.watts()
        if let smc {
            let keys = temperatureKeys
            let cpu = keys.cpu.compactMap { smc.float($0) }, gpu = keys.gpu.compactMap { smc.float($0) }
            reading.cpuTemperature = Self.temperature(cpu)
            reading.gpuTemperature = Self.temperature(gpu)
            reading.cpuHottest = Self.hottest(cpu)
            reading.gpuHottest = Self.hottest(gpu)
            reading.totalPower = keys.power.flatMap { smc.float($0) }.flatMap { $0 > 0 && $0 < 2_000 ? Double($0) : nil }
            reading.fans = !fans ? [] : (0..<fanCount).compactMap { fan in
                guard let rpm = smc.float(named: "F\(fan)Ac"), let low = smc.float(named: "F\(fan)Mn"), let high = smc.float(named: "F\(fan)Mx"),
                      high > 0, rpm >= 0 else { return nil }
                return Fan(rpm: Double(rpm), minimum: Double(low), maximum: Double(high))
            }
        }
        (reading.onBattery, reading.adapterWatts) = Self.powerSource()
        return reading
    }

    /// Whether this Mac runs on its battery now (nil for a Mac without one) and the connected adapter's rated watts.
    static func powerSource() -> (onBattery: Bool?, adapterWatts: Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (nil, nil) }
        let hasBattery = sources.contains { source in
            (IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any])?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
        let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        let watts = (adapter?[kIOPSPowerAdapterWattsKey] as? NSNumber)?.intValue
        return (hasBattery ? providing == kIOPMBatteryPowerKey : nil, watts.flatMap { $0 > 0 ? $0 : nil })
    }

    /// The highest plausible reading of a part's sensors.
    static func hottest(_ values: [Float]) -> Double? { values.filter { $0 > 10 && $0 < 130 }.max().map(Double.init) }

    static func mean(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }

    /// The average of a part's sensors that read a plausible temperature; nil when none does.
    static func temperature(_ values: [Float]) -> Double? {
        mean(values.filter { $0 > 10 && $0 < 130 }.map(Double.init))
    }

    // MARK: CPU

    /// Each core's ticks (user, system, idle, nice) since boot.
    static func cpuTicks() -> [[UInt32]]? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS, let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)) }
        let states = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { cpu in (0..<states).map { UInt32(bitPattern: info[cpu * states + $0]) } }
    }

    /// Each core's busy share between two readings of its ticks; counters that wrapped count from zero.
    static func loads(previous: [[UInt32]], current: [[UInt32]]) -> [Double] {
        zip(previous, current).map { before, now in
            let delta = zip(before, now).map { Double($1 &- $0) }
            guard delta.count == Int(CPU_STATE_MAX) else { return 0 }
            let idle = delta[Int(CPU_STATE_IDLE)], total = delta.reduce(0, +)
            return total > 0 ? max(0, min(1, (total - idle) / total)) : 0
        }
    }

    /// Each logical CPU's cluster ("P" performance, "E" efficiency), as the device tree names them.
    static func cpuClusters() -> [Int: String] {
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return [:] }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var found: [Int: String] = [:]
        while case let cpu = IOIteratorNext(iterator), cpu != 0 {
            defer { IOObjectRelease(cpu) }
            let property = { (name: String) in IORegistryEntryCreateCFProperty(cpu, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
            guard let type = (property("cluster-type") as? Data).map({ String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) else { continue }
            let id: Int?
            switch property("logical-cpu-id") {
            case let number as NSNumber: id = number.intValue
            case let data as Data where data.count >= 4: id = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            default: id = nil
            }
            if let id { found[id] = type }
        }
        return found
    }

    /// macOS's kinds of core, fastest first: each one's name and how many logical CPUs it has (`hw.perflevelN`).
    static func performanceLevels() -> [(name: String, count: Int)] {
        func number(_ key: String) -> Int? {
            var value: Int32 = 0, size = MemoryLayout<Int32>.size
            return sysctlbyname(key, &value, &size, nil, 0) == 0 ? Int(value) : nil
        }
        func text(_ key: String) -> String? {
            var size = 0
            guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var bytes = [CChar](repeating: 0, count: size)
            return sysctlbyname(key, &bytes, &size, nil, 0) == 0 ? String(cString: bytes) : nil
        }
        return (0..<(number("hw.nperflevels") ?? 0)).compactMap { level in
            guard let name = text("hw.perflevel\(level).name"), !name.isEmpty, let count = number("hw.perflevel\(level).logicalcpu") else { return nil }
            return (name, count)
        }
    }

    /// The device tree's clusters (each logical CPU's letter) named by macOS's kinds of core. A cluster takes the
    /// kind with as many CPUs when only one has that many, else the kind whose name starts with its letter; one that
    /// matches neither keeps its letter. Fastest kind first.
    static func coreKinds(clusters: [Int: String], levels: [(name: String, count: Int)]) -> [CoreKind] {
        let groups = Dictionary(grouping: clusters.keys) { clusters[$0] ?? "" }
        var taken = Set<Int>()
        var found: [(rank: Int, kind: CoreKind)] = []
        for (letter, cpus) in groups.sorted(by: { $0.key < $1.key }) {
            let free = levels.indices.filter { !taken.contains($0) }
            let sameCount = free.filter { levels[$0].count == cpus.count }
            let level = (sameCount.count == 1 ? sameCount.first : nil)
                ?? free.first { !letter.isEmpty && levels[$0].name.uppercased().hasPrefix(letter.uppercased()) }
            if let level { taken.insert(level) }
            found.append((level ?? levels.count, CoreKind(name: level.map { levels[$0].name } ?? letter, cpus: Set(cpus))))
        }
        return found.sorted { ($0.rank, $0.kind.name) < ($1.rank, $1.kind.name) }.map(\.kind)
    }

    /// Short labels for kinds of core: "P-cores", "E-cores", "S-cores" by their first letter, or the whole names when
    /// two kinds share one.
    static func shortCoreLabels(_ names: [String]) -> [String] {
        let initials = names.map { $0.first.map { String($0).uppercased() } ?? "" }
        guard Set(initials).count == initials.count, !initials.contains("") else { return names }
        return initials.map { $0 + "-cores" }
    }

    // MARK: GPU

    /// The GPU's busy share, as its driver reports it.
    static func gpuUtilization() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var busiest: Double?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                  let percent = (stats["Device Utilization %"] as? NSNumber)?.doubleValue else { continue }
            busiest = max(busiest ?? 0, min(100, max(0, percent)) / 100)
        }
        return busiest
    }

    /// "Apple M3 Pro · 36 GB", from the Mac itself.
    static let machine: String = {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var name = [CChar](repeating: 0, count: max(1, size))
        let chip = sysctlbyname("machdep.cpu.brand_string", &name, &size, nil, 0) == 0 ? String(cString: name) : ""
        return [chip.isEmpty ? nil : chip, String(format: "%.0f GB", SystemMemory.totalGB)].compactMap { $0 }.joined(separator: " · ")
    }()

    /// The GPU's cores, as its driver reports them.
    static let gpuCores: Int? = {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let cores = IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber { return cores.intValue }
        }
        return nil
    }()
}

/// The GPU's energy, from IOReport's Energy Model group (a library macOS ships but doesn't document, so it is loaded
/// by name and left out when it isn't there): watts since the last reading.
final class GPUEnergy {
    private typealias CopyGroup = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias Subscribe = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary,
                                                 UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> OpaquePointer?
    private typealias Sample = @convention(c) (OpaquePointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Delta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias Text = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias Integer = @convention(c) (CFDictionary, UnsafeMutablePointer<Int32>?) -> Int64

    private let subscription: OpaquePointer
    private let channels: CFMutableDictionary
    private let sample: Sample, delta: Delta, name: Text, unit: Text, integer: Integer
    private var last: (CFDictionary, Date)?

    /// The channel and group, as IOReport names them.
    static let channel = "GPU Energy", group = "Energy Model"

    init?() {
        guard let library = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func symbol<T>(_ name: String) -> T? { dlsym(library, name).map { unsafeBitCast($0, to: T.self) } }
        guard let copyGroup: CopyGroup = symbol("IOReportCopyChannelsInGroup"), let subscribe: Subscribe = symbol("IOReportCreateSubscription"),
              let sample: Sample = symbol("IOReportCreateSamples"), let delta: Delta = symbol("IOReportCreateSamplesDelta"),
              let name: Text = symbol("IOReportChannelGetChannelName"), let unit: Text = symbol("IOReportChannelGetUnitLabel"),
              let integer: Integer = symbol("IOReportSimpleGetIntegerValue"),
              let group = copyGroup(Self.group as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let subscription = subscribe(nil, group, &subscribed, 0, nil), let channels = subscribed?.takeRetainedValue() else { return nil }
        (self.subscription, self.channels, self.sample, self.delta, self.name, self.unit, self.integer) =
            (subscription, channels, sample, delta, name, unit, integer)
    }

    func watts() -> Double? {
        guard let now = sample(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        let date = Date()
        defer { last = (now, date) }
        guard let (before, then) = last, let change = delta(before, now, nil)?.takeRetainedValue(),
              let list = (change as NSDictionary)["IOReportChannels"] as? [CFDictionary] else { return nil }
        let seconds = date.timeIntervalSince(then)
        for channel in list where (name(channel)?.takeUnretainedValue() as String?) == Self.channel {
            let label = unit(channel)?.takeUnretainedValue() as String? ?? ""
            return Self.watts(Double(integer(channel, nil)), unit: label, seconds: seconds)
        }
        return nil
    }

    /// Energy in IOReport's unit over an interval, as watts; nil for a unit it isn't.
    static func watts(_ energy: Double, unit: String, seconds: Double) -> Double? {
        let perJoule: [String: Double] = ["nJ": 1e9, "uJ": 1e6, "µJ": 1e6, "mJ": 1e3, "J": 1]
        guard let scale = perJoule[unit], seconds > 0, energy >= 0 else { return nil }
        return energy / scale / seconds
    }
}

/// Samples SystemSensors every second while something that can be seen watches, keeping the last two minutes.
@MainActor
final class SystemMonitor: ObservableObject {
    static let shared = SystemMonitor()

    struct Sample: Identifiable { let id: Int; let date: Date; let reading: SystemSensors.Reading }

    @Published private(set) var samples: [Sample] = []
    static let interval: TimeInterval = 1
    /// After a change Nearloop makes (a fan speed), samples twice as often for a while, to show it taking effect.
    static let burstInterval: TimeInterval = 0.5
    static let window: TimeInterval = 120
    private var burstUntil = Date.distantPast

    private let sensors = SystemSensors()
    private var watchers = 0
    private var loop: Task<Void, Never>?
    private var nextID = 0

    var latest: SystemSensors.Reading? { samples.last?.reading }

    func watch() {
        watchers += 1
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled, let self {
                let sensors = self.sensors
                let fans = Prefs.defaults.object(forKey: Prefs.showFansKey) as? Bool ?? true
                let reading = await Task.detached(priority: .utility) { sensors.read(fans: fans) }.value
                guard !Task.isCancelled else { return }
                self.record(reading)
                try? await Task.sleep(for: .seconds(Date() < self.burstUntil ? Self.burstInterval : Self.interval))
            }
        }
    }

    /// Samples more often for the next `seconds`.
    func burst(_ seconds: TimeInterval = 10) {
        burstUntil = max(burstUntil, Date().addingTimeInterval(seconds))
    }

    func unwatch() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        loop?.cancel()
        loop = nil
    }

    private func record(_ reading: SystemSensors.Reading) {
        let now = Date()
        samples.append(Sample(id: nextID, date: now, reading: reading))
        nextID += 1
        samples.removeAll { now.timeIntervalSince($0.date) > Self.window + Self.interval }
    }
}
