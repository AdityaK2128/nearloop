import Charts
import SwiftUI

/// Home's System card: GPU, CPU, memory and power, each as its figure now and a graph of the last two minutes.
/// Hovering a graph shows the figure at that moment. Readings come from `SystemMonitor`, which samples only while the
/// card is on screen.
struct SystemCard: View {
    @ObservedObject private var monitor = SystemMonitor.shared

    var body: some View {
        let samples = monitor.samples
        let latest = monitor.latest
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 14, alignment: .top)], alignment: .leading, spacing: 14) {
            MeterPanel(icon: "cpu", title: "CPU", corner: latest?.cpuTemperature.map(Self.degrees), cornerIcon: "thermometer.medium",
                       points: Self.points(samples) { $0.cpu.map { $0 * 100 } }, domain: 0...100, unit: "%", decimals: 0,
                       detail: cpuDetail(latest), detailHelp: cpuHelp(latest))
            MeterPanel(icon: "square.grid.3x3.square", title: "GPU", corner: latest?.gpuTemperature.map(Self.degrees), cornerIcon: "thermometer.medium",
                       points: Self.points(samples) { $0.gpu.map { $0 * 100 } }, domain: 0...100, unit: "%", decimals: 0,
                       detail: gpuDetail(latest))
            memory(samples, latest)
            power(samples, latest)
        }
        .animation(.easeOut(duration: 0.35), value: samples.last?.id)
        .onAppear { monitor.watch() }
        .onDisappear { monitor.unwatch() }
    }

    static func degrees(_ celsius: Double) -> String { String(format: "%.0f°", celsius) }

    static func points(_ samples: [SystemMonitor.Sample], _ value: (SystemSensors.Reading) -> Double?) -> [MeterPanel.Point] {
        samples.compactMap { sample in value(sample.reading).map { MeterPanel.Point(id: sample.id, date: sample.date, value: $0) } }
    }

    private func cpuDetail(_ reading: SystemSensors.Reading?) -> String {
        guard let kinds = reading?.coreKinds, !kinds.isEmpty else { return "\(ProcessInfo.processInfo.activeProcessorCount) cores" }
        return zip(SystemSensors.shortCoreLabels(kinds.map(\.name)), kinds)
            .map { String(format: "%@ %.0f%%", $0, $1.load * 100) }.joined(separator: "  ·  ")
    }

    private func cpuHelp(_ reading: SystemSensors.Reading?) -> String? {
        guard let kinds = reading?.coreKinds, !kinds.isEmpty else { return nil }
        return kinds.map { String(format: "%@ cores: %.0f%% busy", $0.name, $0.load * 100) }.joined(separator: "\n")
    }

    private func gpuDetail(_ reading: SystemSensors.Reading?) -> String {
        [SystemSensors.gpuCores.map { "\($0) cores" }, reading?.gpuPower.map { String(format: "%.1f W", $0) }]
            .compactMap { $0 }.joined(separator: "  ·  ")
    }

    @ViewBuilder
    private func memory(_ samples: [SystemMonitor.Sample], _ latest: SystemSensors.Reading?) -> some View {
        let total = SystemMemory.totalGB
        let pressure = latest?.pressure ?? 1
        let detail: String = {
            if let swap = latest?.swapGB, swap >= 0.1 { return String(format: "%.1f GB swapped to disk", swap) }
            return Prefs.protectMemory ? String(format: "Models can use %.0f GB now", max(0, SystemMemory.safeBudgetGB()))
                                       : "Memory protection is off"
        }()
        MeterPanel(icon: "memorychip", title: "Memory",
                   corner: pressure >= 4 ? "Critical" : pressure >= 2 ? "Elevated" : "Normal",
                   cornerTint: pressure >= 4 ? .red : pressure >= 2 ? .orange : .green,
                   points: Self.points(samples) { $0.memoryUsedGB }, domain: 0...max(1, total),
                   unit: String(format: "of %.0f GB", total), decimals: 1, detail: detail,
                   tint: pressure >= 4 ? .red : pressure >= 2 ? .orange : .accentColor)
    }

    /// The whole Mac's power where the Mac reports it, else the GPU's; left out on a Mac that reports neither.
    @ViewBuilder
    private func power(_ samples: [SystemMonitor.Sample], _ latest: SystemSensors.Reading?) -> some View {
        let whole = samples.contains { $0.reading.totalPower != nil }
        let points = Self.points(samples) { whole ? $0.totalPower : $0.gpuPower }
        if !points.isEmpty || latest == nil {
            let peak = points.map(\.value).max() ?? 0
            MeterPanel(icon: "bolt", title: whole ? "Power" : "GPU Power", corner: nil,
                       points: points, domain: 0...max(10, (peak * 1.2).rounded(.up)), unit: "W", decimals: 1,
                       detail: whole ? (latest?.gpuPower.map { String(format: "GPU %.1f W of it", $0) } ?? "The whole Mac") : "The GPU alone")
        }
    }
}

/// One measure: its figure now, a corner note (a temperature, a state), a line of detail and a graph of the last
/// two minutes. Hovering the graph shows the figure at that moment instead.
struct MeterPanel: View {
    struct Point: Identifiable, Equatable { let id: Int; let date: Date; let value: Double }

    let icon: String
    let title: String
    var corner: String?
    var cornerIcon: String?
    var cornerTint: Color?
    let points: [Point]
    let domain: ClosedRange<Double>
    let unit: String
    let decimals: Int
    let detail: String
    var detailHelp: String?
    var tint: Color = .accentColor

    @State private var hovered: Point?

    var body: some View {
        let shown = hovered ?? points.last
        let end = points.last?.date ?? Date()
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label(title, systemImage: icon).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let corner {
                    HStack(spacing: 3) {
                        if let cornerIcon { Image(systemName: cornerIcon).imageScale(.small) }
                        else if let cornerTint { Circle().fill(cornerTint).frame(width: 6, height: 6) }
                        Text(corner).monospacedDigit()
                    }
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(shown.map { String(format: "%.\(decimals)f", $0.value) } ?? "–")
                        .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText(value: shown?.value ?? 0))
                    Text(unit).font(.callout).foregroundStyle(.secondary)
                }
                Text(hovered.map { Self.ago($0.date, from: end) } ?? detail)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .help(detailHelp ?? "")
            }
            chart(end: end)
        }
        .card(padding: 16)
    }

    static func ago(_ date: Date, from now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date).rounded())
        return seconds < 2 ? "Now" : "\(seconds) seconds ago"
    }

    private func chart(end: Date) -> some View {
        Chart {
            ForEach(points) { point in
                AreaMark(x: .value("Time", point.date), yStart: .value("Base", domain.lowerBound), yEnd: .value(title, point.value))
                    .foregroundStyle(LinearGradient(colors: [tint.opacity(0.26), tint.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("Time", point.date), y: .value(title, point.value))
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.monotone)
            }
            if let hovered {
                RuleMark(x: .value("Time", hovered.date))
                    .foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1))
                PointMark(x: .value("Time", hovered.date), y: .value(title, hovered.value))
                    .symbolSize(64).foregroundStyle(tint)
            }
        }
        .chartXScale(domain: end.addingTimeInterval(-SystemMonitor.window)...end)
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: [domain.lowerBound + (domain.upperBound - domain.lowerBound) / 2]) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3])).foregroundStyle(Color.primary.opacity(0.12))
            }
        }
        .chartLegend(.hidden)
        .chartPlotStyle { $0.background(Color.primary.opacity(0.025)).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous)) }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let frame = proxy.plotFrame.map({ geometry[$0] }),
                                  let date: Date = proxy.value(atX: location.x - frame.minX) else { hovered = nil; return }
                            hovered = points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
                        case .ended:
                            hovered = nil
                        }
                    }
            }
        }
        .frame(height: 58)
        .accessibilityLabel("\(title) over the last two minutes")
    }
}
