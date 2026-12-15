import Foundation
import SwiftUI

/// oMLX's oQh builds (trellis-packed weights declared in `omlx_oqh`) that the Splash in use runs as they are, read from
/// the Hub. What Splash reads is asked of its own engine, never assumed: the oQh version it takes and the models it
/// takes it for, from the messages its engine carries ("Splash reads omlx_oqh version N", "oQh version N requires
/// <model>"). A Splash without them shows no oQh builds.
enum SplashOQh {
    /// What a Splash engine reads of oQh: its version, and the models (Splash's family names) it reads it for. An
    /// empty `families` means the engine named none, so any family it serves.
    struct Support: Equatable {
        let version: Int
        let families: [String]
    }

    struct Build: Identifiable, Equatable {
        let id: String
        let family: String
        let bytes: Int64
        let downloads: Int
        /// The weights Splash keeps in memory: all but the n-gram (PLE) table it reads from the disk.
        var resident: Int64 = 0
        /// The Mac memory it is meant for (`memoryGB(resident:anchor:)`); zero when its files couldn't be read.
        var memoryGB = 0
        var fits: Bool { memoryGB > 0 && Double(memoryGB) <= SystemMemory.totalGB.rounded() }
        var uploader: String { String(id.split(separator: "/").first ?? "") }
        var name: String { String(id.split(separator: "/").last ?? Substring(id)) }
    }

    /// How many builds are shown, and how many of the Hub's trending oQh uploads are read for them.
    static let shown = 8
    static let read = 100

    private static let lock = NSLock()
    nonisolated(unsafe) private static var supports: [String: Support?] = [:]

    /// What this runtime's engine reads, read once per runtime version. Nil when it reads no oQh.
    static func support(of runtime: Splash.Runtime) -> Support? {
        let key = runtime.root.path + "@" + runtime.version
        lock.lock()
        if let known = supports[key] { lock.unlock(); return known }
        lock.unlock()
        let engine = runtime.root.appendingPathComponent("engine/splash")
        let found = (try? Data(contentsOf: engine, options: .alwaysMapped)).flatMap(support(in:))
        lock.lock(); supports[key] = found; lock.unlock()
        return found
    }

    /// Reads the support from an engine's bytes (its messages are plain C strings).
    static func support(in engine: Data) -> Support? {
        guard let version = number(after: "Splash reads omlx_oqh version ", in: engine) else { return nil }
        var families: [String] = []
        var start = engine.startIndex
        let marker = Data("oQh version \(version) requires ".utf8)
        while let found = engine.range(of: marker, in: start..<engine.endIndex) {
            let end = engine[found.upperBound...].firstIndex { $0 == 0 || $0 == 10 } ?? engine.endIndex
            let name = String(decoding: engine[found.upperBound..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !name.contains(" "), !families.contains(name) { families.append(name) }
            start = found.upperBound
        }
        return Support(version: version, families: families)
    }

    private static func number(after text: String, in data: Data) -> Int? {
        guard let found = data.range(of: Data(text.utf8)) else { return nil }
        let digits = data[found.upperBound...].prefix { $0 >= 48 && $0 <= 57 }
        return Int(String(decoding: digits, as: UTF8.self))
    }

    /// The family of Splash's a build is of: the one whose name its source model's (or its own) name holds, the
    /// longest first, so "Qwen4-35B-A3B" isn't taken for a shorter name it contains.
    static func family(of id: String, base: String?, among families: [String]) -> String? {
        let names = [base, id].compactMap { $0?.split(separator: "/").last.map { $0.lowercased() } }
        return families.sorted { $0.count > $1.count }.first { family in names.contains { $0.contains(family.lowercased()) } }
    }

    /// The Hub's most trending oQh uploads this Splash runs: of a family it serves and reads oQh for, in the oQh
    /// version it reads (from each build's config.json), each with its download size. Empty when the Hub can't be
    /// reached or the engine reads no oQh.
    static func builds(support: Support, served: [String], suggestions: [Splash.Suggestion]) async -> [Build] {
        let families = support.families.isEmpty ? served : support.families.filter { family in served.contains { $0.lowercased() == family.lowercased() } }
        guard !families.isEmpty,
              let listing = try? await fetch("https://huggingface.co/api/models?filter=oqh&sort=trendingScore&direction=-1&limit=\(read)&expand[]=baseModels&expand[]=downloads") as? [[String: Any]]
        else { return [] }
        let candidates: [(id: String, family: String, downloads: Int)] = listing.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            let base = ((row["baseModels"] as? [String: Any])?["models"] as? [[String: Any]])?.first?["id"] as? String
            guard let family = family(of: id, base: base, among: families) else { return nil }
            return (id, family, row["downloads"] as? Int ?? 0)
        }
        // Each candidate's config says its oQh version, and its file listing its size: read side by side, kept in order.
        let checked = await withTaskGroup(of: (Int, Build?).self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask {
                    guard let config = try? await fetch("https://huggingface.co/\(candidate.id)/resolve/main/config.json") as? [String: Any],
                          (config["omlx_oqh"] as? [String: Any])?["version"] as? Int == support.version,
                          let weights = await weights(candidate.id) else { return (index, nil) }
                    return (index, Build(id: candidate.id, family: candidate.family, bytes: weights.bytes, downloads: candidate.downloads, resident: weights.resident))
                }
            }
            var found: [(Int, Build)] = []
            for await (index, build) in group { if let build { found.append((index, build)) } }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
        var builds = Array(checked.prefix(shown))
        // Per family, Splash's own MLX build (the first it lists) as the measure of memory.
        var anchors: [String: (memoryGB: Int, resident: Int64)] = [:]
        for family in Set(builds.map(\.family)) {
            guard let listed = suggestions.first(where: { $0.format == "MLX" && $0.name.lowercased() == family.lowercased() }),
                  let weights = await weights(listed.repository) else { continue }
            anchors[family] = (listed.memoryGB, weights.resident)
        }
        for index in builds.indices {
            builds[index].memoryGB = memoryGB(resident: builds[index].resident, anchor: anchors[builds[index].family])
        }
        return builds
    }

    /// The tensors Splash's engine streams from the disk instead of holding in memory: the n-gram (PLE) table, by the
    /// names its engine reads it under (an MLX build's `…ple.ple_embedding.…`, a GGUF's `per_layer_token_embd.weight`).
    static func streamed(_ tensor: String) -> Bool {
        tensor.contains("ple.ple_embedding.") || tensor.hasSuffix("per_layer_token_embd.weight")
    }

    /// A repository's download size and the bytes of it Splash keeps in memory, from its file listing and each
    /// safetensors file's header (the first bytes of the file, not the file). Nil when either can't be read.
    static func weights(_ id: String) async -> (bytes: Int64, resident: Int64)? {
        if let known = lock.withLock({ measured[id] }) { return known }
        guard let info = try? await fetch("https://huggingface.co/api/models/\(id)?blobs=true") as? [String: Any],
              let siblings = info["siblings"] as? [[String: Any]] else { return nil }
        let bytes = siblings.reduce(Int64(0)) { $0 + Int64(($1["size"] as? Int) ?? 0) }
        let shards = siblings.compactMap { $0["rfilename"] as? String }.filter { $0.hasSuffix(".safetensors") }
        guard bytes > 0, !shards.isEmpty else { return nil }
        let tables = await withTaskGroup(of: Int64?.self) { group in
            for shard in shards { group.addTask { await streamedBytes(in: "https://huggingface.co/\(id)/resolve/main/\(shard)") } }
            var sum: Int64? = 0
            for await part in group { sum = part.flatMap { part in sum.map { $0 + part } } }
            return sum
        }
        guard let tables else { return nil }
        let result = (bytes, bytes - tables)
        lock.withLock { measured[id] = result }
        return result
    }

    nonisolated(unsafe) private static var measured: [String: (bytes: Int64, resident: Int64)] = [:]

    /// The bytes of the streamed tensors in one safetensors file, read from its header: an 8-byte length, then JSON
    /// giving each tensor's byte range.
    private static func streamedBytes(in address: String) async -> Int64? {
        guard let url = URL(string: address), let length = await range(url, 0, 7), length.count == 8 else { return nil }
        let size = length.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        guard size > 0, size < 100_000_000, let header = await range(url, 8, 7 + Int(size)),
              let tensors = try? JSONSerialization.jsonObject(with: header) as? [String: Any] else { return nil }
        return tensors.reduce(Int64(0)) { sum, entry in
            guard streamed(entry.key), let offsets = (entry.value as? [String: Any])?["data_offsets"] as? [NSNumber], offsets.count == 2
            else { return sum }
            return sum + offsets[1].int64Value - offsets[0].int64Value
        }
    }

    private static func range(_ url: URL, _ first: Int, _ last: Int) async -> Data? {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(first)-\(last)", forHTTPHeaderField: "Range")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              [200, 206].contains((response as? HTTPURLResponse)?.statusCode) else { return nil }
        return data.count > last - first + 1 ? data.prefix(last - first + 1) : data
    }

    /// The Mac memory a build is meant for. Splash's own list says what memory it means its MLX build of the
    /// family for (`anchor`: that figure, and the bytes that build keeps in memory), so a build is held to the same
    /// figure per byte kept in memory. Without one, it is held to the share of memory `Kapitsa.fitLabel` calls tight.
    static func memoryGB(resident: Int64, anchor: (memoryGB: Int, resident: Int64)?) -> Int {
        guard resident > 0 else { return 0 }
        if let anchor, anchor.resident > 0, anchor.memoryGB > 0 {
            return Int((Double(anchor.memoryGB) * Double(resident) / Double(anchor.resident)).rounded(.up))
        }
        return Int((Double(resident) / 1e9 / 0.85).rounded(.up))
    }

    private static func fetch(_ address: String) async throws -> Any? {
        guard let url = URL(string: address) else { return nil }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try JSONSerialization.jsonObject(with: data)
    }
}

/// Discover › Splash's list of oQh builds: download one, or see it installed.
struct SplashOQhSection: View {
    let builds: [SplashOQh.Build]
    let support: SplashOQh.Support
    let version: String
    @ObservedObject var store = AppStore.shared
    @ObservedObject var downloads = SplashDownloads.shared

    private var families: String { Array(Set(builds.map(\.family))).sorted().joined(separator: ", ") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "oQh Builds",
                          detail: "oMLX’s trellis-packed builds of \(families), which Splash \(version) runs")
            LazyVStack(spacing: 10) {
                ForEach(builds) { build in row(build) }
            }
            Text("Sizes are the download. They include the model’s n-gram (PLE) table, which Splash reads from the disk as it needs it, so a build takes less memory than its size: hover over Fits or Needs to see how much. Splash also downloads the model’s DFlash2 draft if it isn’t here yet. Files go to \(SplashMover.short(SplashStorage.current))\(free.map { ", which has \($0) free" } ?? "").")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var freeBytes: Int64? {
        try? SplashStorage.current.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    private var free: String? { freeBytes.map { String(format: "%.0f GB", Double($0) / 1e9) } }

    private func row(_ build: SplashOQh.Build) -> some View {
        let installed = store.models.first { $0.engine == .splash && $0.engineModel == build.id }.map { $0.status != .incomplete }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(build.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        Text(build.uploader).font(.caption).foregroundStyle(.tertiary)
                    }
                    HStack(spacing: 10) {
                        Text(build.family).font(.caption.monospaced()).foregroundStyle(.green)
                        Text(String(format: "%.1f GB download", Double(build.bytes) / 1e9)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        if build.memoryGB > 0 { fit(build) }
                        Label("\(build.downloads)", systemImage: "arrow.down").font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                        Link("Model card ↗", destination: URL(string: "https://huggingface.co/\(build.id)")!).font(.caption)
                    }
                }
                Spacer(minLength: 8)
                if installed == true {
                    SplashInstalledAction(model: build.id)
                } else if let short = room(for: build, installed: installed) {
                    Button("Download") {}.disabled(true).help(short)
                } else {
                    SplashDownloadAction(model: build.id, estimateGB: Int((Double(build.bytes) / 1e9).rounded(.up)), again: installed == false)
                }
            }
            if let job = downloads.jobs[build.id] { SplashProgress(job: job) }
            if installed != true, let short = room(for: build, installed: installed) {
                Label(short, systemImage: "externaldrive.badge.exclamationmark").font(.caption).foregroundStyle(.orange)
            }
        }.card()
    }

    private func fit(_ build: SplashOQh.Build) -> some View {
        HStack(spacing: 5) {
            Circle().fill(build.fits ? Color.green : Color.red).frame(width: 6, height: 6)
            Text(build.fits ? "Fits" : "Needs \(build.memoryGB) GB").font(.caption).foregroundStyle(.secondary)
        }.help(String(format: "Meant for Macs with about %d GB of memory: Splash keeps %.1f GB of it in memory and reads the %.1f GB n-gram table from the disk. This Mac has %d GB.",
                      build.memoryGB, Double(build.resident) / 1e9, Double(build.bytes - build.resident) / 1e9, Int(SystemMemory.totalGB.rounded())))
    }

    /// Why a download can't start: the drive Splash downloads to has less room than the build. Nil when it has
    /// room, when its room can't be read, or once a download of it has begun (its files so far are there already).
    private func room(for build: SplashOQh.Build, installed: Bool?) -> String? {
        guard downloads.jobs[build.id] == nil, installed == nil, let free = freeBytes, free < build.bytes else { return nil }
        return String(format: "Needs %.1f GB free; %@ has %.1f GB. Free up room, or choose another drive in Settings.",
                      Double(build.bytes) / 1e9, SplashMover.short(SplashStorage.current), Double(free) / 1e9)
    }
}
