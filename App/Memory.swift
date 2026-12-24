import Darwin
import Foundation
import Metal

/// What macOS can give a model right now, read the way Activity Monitor does.
enum SystemMemory {
    static var totalGB: Double { Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 }

    /// Memory macOS can hand out without swapping, as Activity Monitor computes it: everything except wired
    /// memory, compressed memory and app memory (anonymous pages that are not purgeable). Cached files and
    /// inactive pages count as available, because macOS reclaims them on demand.
    static func availableGB() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return totalGB / 2 }
        let appPages = UInt64(stats.internal_page_count) - min(UInt64(stats.internal_page_count), UInt64(stats.purgeable_count))
        let used = Double(UInt64(stats.wire_count) + UInt64(stats.compressor_page_count) + appPages) * Double(vm_kernel_page_size) / 1_073_741_824
        return max(0, totalGB - used)
    }

    /// 1 normal, 2 warning, 4 critical.
    static func pressure() -> Int {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? Int(level) : 0
    }

    static func swapUsedGB() -> Double {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        return sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 ? Double(usage.xsu_used) / 1_073_741_824 : 0
    }

    /// GPU memory Kapitsa may hold with Memory Protection on: what other apps leave, less the reserve, and
    /// never above Kapitsa's own ceiling (Metal's recommended working set, about 94% of RAM).
    static func safeBudgetGB(margin: Double = Prefs.memoryMargin) -> Double {
        let budget = max(0, min(availableGB() - margin, totalGB * 0.9))
        return (budget * 10).rounded(.down) / 10
    }

    /// How to load a model Memory Protection declines.
    static let anywayHint = "turn off Memory Protection in Settings › Memory to load it anyway, at your own risk"

    /// Why Memory Protection declines a model, and what the user can do about it. A model larger than the Mac's
    /// whole memory isn't offered the way around: turning the protection off wouldn't make it run.
    static func shortfall(_ name: String, needGB: Double, budgetGB: Double, margin: Double = Prefs.memoryMargin,
                          total: Double = totalGB, with detail: String = "") -> String {
        let need = String(format: "%.1f GB", needGB) + detail
        if needGB > total { return "\(name) needs about \(need), more than this Mac has (\(String(format: "%.0f", total)) GB)." }
        return String(format: "Not enough free memory: %@ needs about %@, and %.1f GB is free after keeping %.1f GB for other apps. Close some apps, or %@.",
                      name, need, budgetGB, margin, anywayHint)
    }

    enum Fit { case comfortable, reclaims, tight }

    /// How a model sits on this Mac right now at this need. An engine that fits the model itself (Splash) holds
    /// back and keeps the rest on the SSD rather than fail, so for it a large need squeezes other apps at worst.
    static func fit(_ model: LocalModel, needGB: Double) -> Fit {
        let fit = fit(needGB: needGB)
        return fit == .tight && managedNeed(model) != nil ? .reclaims : fit
    }

    /// How a model of this size sits on this Mac right now.
    static func fit(needGB: Double) -> Fit {
        if needGB > totalGB * 0.85 { return .tight }
        if needGB > availableGB() - Prefs.memoryMargin { return .reclaims }
        return .comfortable
    }

    /// What a model needs when its engine fits it to memory itself, as Splash does: it reads from the SSD the
    /// weights it can stream (experts, embedding tables) and the KV cache of long contexts, so the context barely
    /// changes it. The memory Splash allocated when the model last loaded; before that, what Splash's own list
    /// says it is meant for, as the share of such a Mac's memory the GPU may use. Nil for other engines.
    static func managedNeed(_ model: LocalModel) -> (gb: Double, source: NeedSource)? {
        guard model.engine == .splash else { return nil }
        let full = Double(model.size) / 1_073_741_824 + (model.drafter.isEmpty ? 0 : folderWeightsGB(model.drafter)) + 1.0
        if let bytes = Prefs.allocatedMeasured[measureKey(model)] ?? Prefs.allocatedMeasured[model.path], bytes > 0 {
            return (Double(bytes) / 1_073_741_824 + 0.5, .measured)
        }
        // Another build of the same model (family and format) measured on this Mac: what it held, give or take the
        // difference in the files' sizes. Builds of one model stream the same parts.
        if let sibling = Prefs.familyMeasured[familyKey(model)], sibling.path != model.path, sibling.allocated > 0 {
            let gb = (Double(sibling.allocated) + Double(model.size - sibling.size)) / 1_073_741_824 + 0.5
            return (min(full, max(1, gb)), .sibling(sibling.name))
        }
        guard let mac = Splash.listedMemoryGB(model) else { return nil }
        return (min(full, Double(mac) * gpuShare), .listed(mac))
    }

    enum NeedSource { case measured, sibling(String), listed(Int) }

    /// The memory an engine that fits models itself (Splash) lets a model grow to by default: the GPU's
    /// recommended working set, leaving a tenth of the Mac's memory to the rest.
    static var managedBudgetGB: Double { min(totalGB * gpuShare, totalGB * 0.9) }

    /// Whether, at this context, part of a long conversation would go to the SSD: slower, not a failure.
    static func spillsToSSD(_ model: LocalModel, tokens: Int) -> Bool {
        guard let managed = managedNeed(model) else { return false }
        if let resident = residentTokens(model) { return tokens > resident }
        guard let kv = kvBytesPerToken(model) else { return false }
        return managed.gb + Double(kv.bytes) * Double(tokens) / 1_073_741_824 > managedBudgetGB
    }

    /// The tokens of context the engine said it can keep in memory for this model, or for another build of it when
    /// this one hasn't loaded yet. It counts the memory it frees as a conversation grows (streamed experts give
    /// theirs back), so it is the better guide to when the SSD takes over than the KV cache alone.
    ///
    /// A load with 4-bit context that hasn't been measured yet goes by an 8-bit load's figure, which it holds about
    /// 8 / 4.5 times as many tokens of (`fourBitShare`).
    static func residentTokens(_ model: LocalModel) -> Int? {
        if let own = Prefs.residentMeasured[measureKey(model)], own > 0 { return own }
        let unmeasured = { (tokens: Int) -> Int in model.takesFourBitKV ? Int(Double(tokens) / fourBitShare) : tokens }
        if let plain = Prefs.residentMeasured[model.path], plain > 0 { return unmeasured(plain) }
        guard let sibling = Prefs.familyMeasured[familyKey(model)], sibling.path != model.path,
              let resident = sibling.resident, resident > 0 else { return nil }
        return unmeasured(resident)
    }

    /// The memory 4-bit context (NVFP4) takes for what 8-bit takes 1 of: 4 bits a value and an 8-bit scale for each
    /// 16 values, against 8 bits a value.
    static let fourBitShare = 4.5 / 8

    /// The model a measurement stands for: its family and format, under its engine.
    static func familyKey(_ model: LocalModel) -> String { "\(model.engine.rawValue)|\(model.architecture)|\(model.format)" }

    /// Where a model's measurements are kept: by its path, and apart for each loop it loads with (Home › Loop),
    /// whose passes each keep their own KV, so far fewer tokens fit than without it.
    static func measureKey(_ path: String, loop: String?) -> String {
        loop.map { path + " | loop: " + $0 } ?? path
    }
    /// The key for what the model loads with next: its loop, LoRA and lighter weights (`ServeSettings.variant`).
    static func measureKey(_ model: LocalModel) -> String {
        measureKey(model.path, loop: ServeSettings.variant(loop: Prefs.loopAdapter(for: model)?.label,
                                                           lora: Prefs.lora(for: model)?.name,
                                                           lighterWeights: model.engine == .splash && Prefs.splashLighterWeights,
                                                           fourBitKV: model.takesFourBitKV))
    }

    /// Remembers what the engine allocated for a model, for it and for other builds of the same model; a load with a
    /// loop (`loop`, its label) only for that model with that loop, so it never stands for a plain load.
    static func rememberAllocated(_ bytes: Int64, resident: Int?, for model: LocalModel, loop: String? = nil) {
        let (allocated, resident) = remember(bytes, resident: resident, key: measureKey(model.path, loop: loop))
        guard loop == nil else { return }
        var families = Prefs.familyMeasured
        families[familyKey(model)] = .init(path: model.path, name: model.name, size: model.size, allocated: allocated, resident: resident)
        Prefs.familyMeasured = families
    }

    /// How many recent loads of a model its estimate goes by.
    static let measuredLoads = 5

    /// Adds one load's measurement to the model's recent ones under `key` and keeps their median as its figure:
    /// what an engine like Splash holds at load depends on the memory free at that moment and the context it was
    /// loaded with, so the last load alone would move the estimates up and down from one day to the next. A figure
    /// kept from before there was a history counts as one earlier load. Returns the figures now kept.
    @discardableResult
    static func remember(_ bytes: Int64, resident: Int?, key: String) -> (allocated: Int64, resident: Int?) {
        var history = Prefs.measurementHistory
        var entry = history[key] ?? Prefs.Measurements(
            allocated: Prefs.allocatedMeasured[key].map { [$0] } ?? [],
            resident: Prefs.residentMeasured[key].map { [$0] } ?? [])
        entry.allocated = Array((entry.allocated + [bytes]).suffix(measuredLoads))
        if let resident, resident > 0 { entry.resident = Array((entry.resident + [resident]).suffix(measuredLoads)) }
        history[key] = entry
        Prefs.measurementHistory = history

        let allocated = median(entry.allocated) ?? bytes
        let residentTokens = median(entry.resident.map(Int64.init)).map(Int.init)
        var measured = Prefs.allocatedMeasured
        measured[key] = allocated
        Prefs.allocatedMeasured = measured
        var residents = Prefs.residentMeasured
        residents[key] = residentTokens
        Prefs.residentMeasured = residents
        return (allocated, residentTokens)
    }

    /// The middle value; with an even count, the mean of the two in the middle.
    static func median(_ values: [Int64]) -> Int64? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    /// Lends each measured model's figure to the other builds of the same model that have none to go by: a
    /// measurement taken before builds shared theirs, or whose remembered build has since been removed.
    static func shareMeasurements(_ models: [LocalModel]) {
        var families = Prefs.familyMeasured
        let measured = Prefs.allocatedMeasured
        let present = Set(models.map(\.path))
        var changed = false
        for (key, entry) in families where !present.contains(entry.path) { families[key] = nil; changed = true }
        for model in models where model.engine == .splash {
            guard let bytes = measured[model.path], bytes > 0, families[familyKey(model)] == nil else { continue }
            families[familyKey(model)] = .init(path: model.path, name: model.name, size: model.size, allocated: bytes,
                                               resident: Prefs.residentMeasured[model.path])
            changed = true
        }
        if changed { Prefs.familyMeasured = families }
    }

    /// The share of memory macOS lets the GPU use (Metal's recommended working set), on this Mac.
    static let gpuShare: Double = {
        guard let device = MTLCreateSystemDefaultDevice(), totalGB > 0 else { return 0.75 }
        return min(1, Double(device.recommendedMaxWorkingSetSize) / 1_073_741_824 / totalGB)
    }()

    /// Rough need of a model at a small working set: weights, drafter, and KV/buffers.
    static func estimatedNeedGB(_ model: LocalModel) -> Double {
        if let managed = managedNeed(model) { return managed.gb }
        let drafter = model.drafter.isEmpty ? 0 : folderWeightsGB(model.drafter)
        return Double(model.size) / 1_073_741_824 + drafter + 1.5
    }

    /// KV-cache bytes per token: measured by Kapitsa when the model last loaded, else from its config.
    static func kvBytesPerToken(_ model: LocalModel) -> (bytes: Int, measured: Bool)? {
        if let measured = Prefs.kvMeasured[model.path], measured > 0 { return (measured, true) }
        let share = model.takesFourBitKV ? fourBitShare : 1
        return model.kvBytesPerToken.flatMap { $0 > 0 ? (max(1, Int(Double($0) * share)), false) : nil }
    }

    /// Weights, drafter and buffers, plus one conversation of `tokens`; nil when the per-token cost is unknown.
    static func estimatedNeedGB(_ model: LocalModel, tokens: Int) -> Double? {
        if let managed = managedNeed(model) {
            // The conversation grows in memory up to the engine's budget; past it, the engine keeps the rest on the
            // SSD. Where the engine said how many tokens it keeps in memory, the growth reaches the budget there;
            // otherwise the KV cache's own size per token stands in.
            let budget = max(managed.gb, managedBudgetGB)
            if let resident = residentTokens(model) {
                return managed.gb + (budget - managed.gb) * min(1, Double(tokens) / Double(resident))
            }
            let kv = kvBytesPerToken(model).map { Double($0.bytes) * Double(tokens) / 1_073_741_824 } ?? 0
            return min(managed.gb + kv, budget)
        }
        guard let kv = kvBytesPerToken(model) else { return nil }
        let drafter = model.drafter.isEmpty ? 0 : folderWeightsGB(model.drafter)
        return Double(model.size) / 1_073_741_824 + drafter + 1.0 + Double(kv.bytes) * Double(tokens) / 1_073_741_824
    }

    /// How many tokens of context fit in the memory Kapitsa may use now, after the weights.
    static func tokensThatFit(_ model: LocalModel) -> Int? {
        // An engine that fits the model itself keeps what memory can't hold of a long context on the SSD.
        guard managedNeed(model) == nil else { return nil }
        guard let kv = kvBytesPerToken(model), let base = estimatedNeedGB(model, tokens: 0) else { return nil }
        let budget = Prefs.protectMemory ? safeBudgetGB() : totalGB * 0.9
        let tokens = (budget - base) * 1_073_741_824 / Double(kv.bytes)
        guard tokens.isFinite else { return nil }
        // Converting a Double outside Int's range would crash; no context comes near either bound.
        return Int(min(max(0, tokens), 1e15))
    }

    static func folderWeightsGB(_ path: String) -> Double {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names.filter { $0.hasSuffix(".safetensors") && !$0.hasPrefix(".") }.reduce(0.0) { total, name in
            total + Double(FileManager.default.sizeFollowingLinks(atPath: path + "/" + name)) / 1_073_741_824
        }
    }

    static func allocatedBytes(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            total += Int64(values?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
