import SwiftUI

struct BenchmarksView: View {
    @ObservedObject var store = AppStore.shared
    @ObservedObject var runner = BenchmarkRunner.shared
    @ObservedObject var server = ServerController.shared
    @State private var pick = ""
    @State private var sort = Sort.writing

    enum Sort: String, CaseIterable, Identifiable {
        case writing = "Generation", reading = "Prefill", memory = "Memory", name = "Name"
        var id: String { rawValue }
    }

    struct Row: Identifiable {
        let id: String
        let name: String
        let writing: Double?
        let note: String?
        let reading: Double
        let firstToken: Double
        let toolsPass: Bool
        let peak: Double
        let decoding: String
        let date: Date
    }

    var rows: [Row] {
        let all = store.benchmarks.map { result in
            Row(id: result.id, name: store.model(at: result.modelPath ?? "")?.name ?? result.modelName,
                writing: result.writing, note: result.noGeneration, reading: result.reading ?? 0, firstToken: result.firstToken ?? 0,
                toolsPass: result.toolsPass, peak: result.peakGB ?? 0,
                decoding: (result.engine == Engine.kapitsa.name ? "" : result.engine + " · ")
                    + (result.usesDrafter ? "DFlash2" : result.decoding.contains("MTP") ? "MTP" : "Standard"),
                date: result.date ?? .distantPast)
        }
        switch sort {
        case .writing: return all.sorted { ($0.writing ?? -1) > ($1.writing ?? -1) }
        case .reading: return all.sorted { $0.reading > $1.reading }
        case .memory: return all.sorted { $0.peak < $1.peak }
        case .name: return all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    var body: some View {
        PageScaffold(title: "Benchmarks", subtitle: "Generation speed, prefill speed, time to first token, tool calling and peak memory, measured with Kapitsa’s benchmark protocol. Kapitsa models run Kapitsa’s own benchmark; models of other engines run the same tests through their engine’s API.") {
            runCard
            if !store.agentResults.isEmpty {
                AgentScores(results: store.agentResults) { store.model(at: $0.modelPath ?? "")?.name ?? $0.modelName }
            }
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Results", detail: rows.isEmpty ? nil : rows.count == 1 ? "1 run" : "\(rows.count) runs") {
                    Picker("Sort by", selection: $sort) {
                        ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                if rows.isEmpty {
                    ContentUnavailableView("No Benchmarks", systemImage: "gauge.with.dots.needle.33percent",
                                           description: Text("Run a benchmark to measure model performance on this Mac."))
                        .frame(maxWidth: .infinity).padding(.vertical, 30).card()
                } else {
                    // Drop the Decoding column rather than squeezing the others when the window is narrow.
                    ViewThatFits(in: .horizontal) {
                        resultsTable(compact: false)
                        resultsTable(compact: true)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Link("Compare with other Macs and engines in Kapitsa’s published results ↗", destination: URL(string: "https://github.com/nace-ai/kapitsa#benchmarks")!)
                    .font(.callout)
                Text((Prefs.protectMemory
                      ? "Benchmarks start only when the model fits in available memory, and stop automatically under critical memory pressure, swap activity or low free memory."
                      : "Memory Protection is off (Settings › Memory): benchmarks start whatever memory is free, and stop only under critical memory pressure.")
                     + " Results: \((BenchmarkStore.folder.path as NSString).abbreviatingWithTildeInPath)")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func resultsTable(compact: Bool) -> some View {
        let fastest = max(1, rows.compactMap(\.writing).max() ?? 1)
        return Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 0) {
            GridRow {
                Text("Model")
                Text("Generation (tok/s)").gridColumnAlignment(.trailing)
                Text("Prefill (tok/s)").gridColumnAlignment(.trailing)
                Text("TTFT").gridColumnAlignment(.trailing).help("Time to first token at a 4K-token prompt")
                Text("Tool Calling")
                Text("Peak Memory").gridColumnAlignment(.trailing)
                if !compact { Text("Decoding") }
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.bottom, 10)
            ForEach(rows) { row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Capsule().fill(Color.accentColor.opacity(0.55))
                            .frame(width: row.writing.map { max(4, 150 * $0 / fastest) } ?? 4, height: 3)
                    }
                    // The name column takes the room the numbers leave, so names truncate only when it runs out.
                    .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                    Text(row.writing.map { String(format: "%.1f", $0) } ?? "—").fontWeight(.semibold).monospacedDigit()
                        .foregroundStyle(row.writing == nil ? .secondary : .primary).help(row.note ?? "")
                    Text(String(format: "%.0f", row.reading)).monospacedDigit()
                    Text(String(format: "%.1f s", row.firstToken)).monospacedDigit()
                    Label(row.toolsPass ? "Pass" : "Fail", systemImage: row.toolsPass ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(row.toolsPass ? .green : .secondary)
                    Text(String(format: "%.1f GB", row.peak)).monospacedDigit()
                    if !compact { Text(row.decoding).foregroundStyle(.secondary).lineLimit(1) }
                }
                .font(.callout).padding(.vertical, 10)
            }
        }.card()
    }

    private var runCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let model = runner.running {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Benchmarking \(model.name)…").font(.headline)
                    Spacer()
                    Button("Cancel", role: .destructive) { runner.cancel() }
                }
                Text(runner.lines.suffix(4).joined(separator: "\n")).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        runDescription.fixedSize()
                        Spacer(minLength: 16)
                        runControls
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        runDescription
                        runControls
                    }
                }
                if let outcome = runner.outcome {
                    let done = outcome.hasSuffix(" complete.")
                    Label(outcome, systemImage: done ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(done ? .green : .orange)
                }
            }
        }.card()
    }

    private var runDescription: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("New Benchmark").font(.headline)
            Text(!server.canLoad ? "Stop the loaded model first; a benchmark needs the memory to itself." : "Typically 3–8 minutes. Requires no model to be running.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Agent Test: nine tool-call tasks a coding agent meets, a 32K-token prompt, writing speed and the context that fits in memory, as one agent-ready score.")
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The model's name, and what its best run measured when it has one, so the list says which models are still
    /// to be benchmarked without a look at the table.
    private func pickerLabel(_ model: LocalModel) -> String {
        guard let result = store.benchmark(for: model) else { return model.engine == .kapitsa ? model.name : "\(model.name) (\(model.engine.name))" }
        let name = model.engine == .kapitsa ? model.name : "\(model.name) (\(model.engine.name))"
        return name + (result.writing.map { String(format: "  ·  %.0f tok/s", $0) } ?? "  ·  benchmarked")
    }

    private var runControls: some View {
        HStack(spacing: 10) {
            Picker("Model", selection: $pick) {
                Text("Select Model").tag("")
                // An engine with a benchmark of its own runs it; any other runs Nearloop's over its API.
                ForEach(store.runnable) { Text(pickerLabel($0)).tag($0.path) }
            }.labelsHidden().fixedSize()
            Button("Run") {
                if let model = store.model(at: pick) { store.runBenchmark(model) }
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(pick.isEmpty || !server.canLoad)
            Button("Agent Test") {
                if let model = store.model(at: pick) { store.runAgentTest(model) }
            }.controlSize(.large).disabled(pick.isEmpty || !server.canLoad)
                .help("Loads the model with room for a 32K-token prompt and runs the agent tasks against it: about 2–10 minutes.")
        }.fixedSize(horizontal: false, vertical: true)
    }
}

/// The agent tests run on this Mac, best score first: each model's latest.
struct AgentScores: View {
    /// Newest first.
    let results: [AgentResult]
    let name: (AgentResult) -> String

    var body: some View {
        var seen = Set<String>()
        let latest = results.filter { seen.insert($0.modelPath ?? $0.modelName).inserted }
            .sorted { $0.score.total > $1.score.total }
        return VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Agent-Ready Score", detail: "Tool calls 40 · reading a 32K prompt 20 · writing 20 · context in memory 20")
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 0) {
                GridRow {
                    Text("Model")
                    Text("Score").gridColumnAlignment(.trailing)
                    Text("Tool Calls").gridColumnAlignment(.trailing)
                    Text("32K Prompt").gridColumnAlignment(.trailing).help("Time to read a 32K-token prompt, at the speed measured")
                    Text("Writing").gridColumnAlignment(.trailing)
                    Text("Context").gridColumnAlignment(.trailing).help("The longest conversation that fits in memory")
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.bottom, 10)
                ForEach(latest) { result in
                    let score = result.score
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(name(result)).font(.callout.weight(.medium))
                                .lineLimit(1).truncationMode(.middle)
                            Text(score.grade).font(.caption).foregroundStyle(Self.color(score.total))
                        }.frame(minWidth: 120, maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                        .help(score.limit ?? "")
                        Text("\(score.total)").font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(Self.color(score.total))
                        Text("\(result.right + (result.mending ? result.mended : 0)) of \(result.tasks.count)").monospacedDigit()
                            .help(Self.tasks(result))
                        Text(score.readSeconds.map { Self.seconds($0) } ?? "Didn’t fit").monospacedDigit()
                            .foregroundStyle(score.readSeconds == nil ? .secondary : .primary)
                            .help(result.readTokens.map { "Read \(compactTokens($0)) tokens at \(Int(result.readingSpeed ?? 0)) tok/s" } ?? "Too little context fits to read a long prompt")
                        Text(result.writing.map { String(format: "%.0f tok/s", $0) } ?? "—").monospacedDigit()
                        Text(result.usable > 0 ? compactTokens(result.usable) : "—").monospacedDigit()
                    }
                    .font(.callout).padding(.vertical, 10)
                }
            }.card()
        }
    }

    static func color(_ total: Int) -> Color { total >= 80 ? .green : total >= 60 ? .accentColor : total >= 40 ? .orange : .secondary }

    static func seconds(_ value: Double) -> String { value < 60 ? String(format: "%.0f s", value) : String(format: "%.1f min", value / 60) }

    /// Each task's outcome, for the tool-call cell's help.
    static func tasks(_ result: AgentResult) -> String {
        result.tasks.map { task in
            switch task.outcome {
            case .right: return "✓ \(task.name)"
            case .mended: return "✓ \(task.name): right once Nearloop mended the call" + (result.mending ? "" : " (Repair Tool Calls is off, so not counted)")
            case .wrong: return "✗ \(task.name)"
            }
        }.joined(separator: "\n")
    }
}
