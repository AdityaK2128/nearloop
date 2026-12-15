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
    static func builds(support: Support, served: [String]) async -> [Build] {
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
                          let files = await HuggingFace.files(candidate.id) else { return (index, nil) }
                    return (index, Build(id: candidate.id, family: candidate.family, bytes: files.bytes, downloads: candidate.downloads))
                }
            }
            var found: [(Int, Build)] = []
            for await (index, build) in group { if let build { found.append((index, build)) } }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return Array(checked.prefix(shown))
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
                          detail: "oMLX’s trellis-packed builds of \(families), which Splash \(version) runs as they are · most trending first")
            LazyVStack(spacing: 10) {
                ForEach(builds) { build in row(build) }
            }
            Text("Sizes are the download. They include the model’s n-gram (PLE) table, which Splash reads from the disk as it needs it, so a build takes less memory than its size. Splash also downloads the model’s DFlash2 draft if it isn’t here yet. Files go to \(SplashMover.short(SplashStorage.current))\(free.map { ", which has \($0) free" } ?? "").")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var free: String? {
        guard let bytes = try? SplashStorage.current.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        else { return nil }
        return String(format: "%.0f GB", Double(bytes) / 1e9)
    }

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
                        Text(String(format: "%.1f GB", Double(build.bytes) / 1e9)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Label("\(build.downloads)", systemImage: "arrow.down").font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                        Link("Model card ↗", destination: URL(string: "https://huggingface.co/\(build.id)")!).font(.caption)
                    }
                }
                Spacer(minLength: 8)
                if installed == true {
                    Label("Installed", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                } else {
                    SplashDownloadAction(model: build.id, estimateGB: Int((Double(build.bytes) / 1e9).rounded(.up)), again: installed == false)
                }
            }
            if let job = downloads.jobs[build.id] { SplashProgress(job: job) }
        }.card()
    }
}
