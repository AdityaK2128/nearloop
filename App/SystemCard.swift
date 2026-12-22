import Charts
import SwiftUI

/// Home's System card: GPU, CPU, memory and power, each as its figure now and a graph of the last two minutes.
/// Hovering a graph shows the figure at that moment. Readings come from `SystemMonitor`, which samples only while the
/// card's window can be seen. Drawn to cost little: the graphs step once per reading rather than animating, and the
/// fans are turned by Core Animation.
struct SystemCard: View {
    @ObservedObject private var monitor = SystemMonitor.shared

    var body: some View {
        let samples = monitor.samples
        let latest = monitor.latest
        VStack(alignment: .leading, spacing: 14) {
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
        ThermalsCard(samples: samples)
        }
        .background(WhileSeen(start: { monitor.watch() }, stop: { monitor.unwatch() }))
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
            let available = String(format: "%.1f GB available", max(0, (latest?.memoryTotalGB ?? total) - (latest?.memoryUsedGB ?? 0)))
            if let swap = latest?.swapGB, swap >= 0.1 { return available + String(format: "  ·  %.1f GB swapped", swap) }
            return available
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
            let source: (text: String, icon: String)? = latest?.onBattery == true ? ("Battery", "battery.75")
                : latest?.adapterWatts.map { ("\($0) W adapter", "powerplug") }
            MeterPanel(icon: "bolt", title: whole ? "Power" : "GPU Power", corner: source?.text, cornerIcon: source?.icon,
                       points: points, domain: 0...max(10, (peak * 1.2).rounded(.up)), unit: "W", decimals: 1,
                       detail: whole ? (["Whole Mac"] + [latest?.gpuPower.map { String(format: "GPU %.1f W", $0) }].compactMap { $0 })
                                           .joined(separator: "  ·  ")
                                     : "The GPU alone",
                       detailHelp: whole ? "Everything this Mac draws: CPU, GPU, memory, SSD, display, fans and the rest. The GPU's share follows." : nil)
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

/// Under the System panels: the CPU's and the GPU's average temperatures over the last two minutes, each one's hottest
/// sensor, and each fan's speed within its range. A Mac without fans shows the temperatures alone; one that reports
/// no temperatures shows nothing.
struct ThermalsCard: View {
    let samples: [SystemMonitor.Sample]
    @State private var hovered: Int?
    @ObservedObject private var control = FanControl.shared
    @AppStorage(Prefs.showTemperaturesKey, store: Prefs.defaults) private var showTemperatures = true
    @AppStorage(Prefs.showFansKey, store: Prefs.defaults) private var showFans = true

    static let cpuColor = Color(nsColor: .systemBlue), gpuColor = Color(nsColor: .systemPink)

    struct Line: Identifiable { let id: String; let sample: Int; let date: Date; let part: String; let celsius: Double }

    var body: some View {
        let lines = !showTemperatures ? [] : samples.flatMap { sample -> [Line] in
            [("CPU", sample.reading.cpuTemperature), ("GPU", sample.reading.gpuTemperature)].compactMap { part, value in
                value.map { Line(id: "\(part)\(sample.id)", sample: sample.id, date: sample.date, part: part, celsius: $0) }
            }
        }
        let fans = showFans ? samples.last?.reading.fans ?? [] : []
        if !lines.isEmpty || !fans.isEmpty {
            HStack(alignment: .top, spacing: 20) {
                if !lines.isEmpty { temperatures(lines) }
                if !lines.isEmpty && !fans.isEmpty { Divider() }
                if !fans.isEmpty { fanList(fans).frame(width: lines.isEmpty ? nil : 250) }
            }
            .card(padding: 16)
        }
    }

    private func temperatures(_ lines: [Line]) -> some View {
        let shown = samples.first { $0.id == hovered } ?? samples.last
        let end = samples.last?.date ?? Date()
        let values = lines.map(\.celsius)
        let low = max(0, ((values.min() ?? 30) - 8) / 10).rounded(.down) * 10
        let high = max(low + 30, (((values.max() ?? 60) + 8) / 10).rounded(.up) * 10)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Label("Temperatures", systemImage: "thermometer.medium").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                legend("CPU", Self.cpuColor, shown?.reading.cpuTemperature)
                legend("GPU", Self.gpuColor, shown?.reading.gpuTemperature)
            }
            Text(Self.caption(shown?.reading, ago: hovered != nil ? shown.map { MeterPanel.ago($0.date, from: end) } : nil))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                .help("The lines are the averages of the CPU's and the GPU's sensors; hottest is each one's highest sensor.")
            Chart {
                ForEach(lines) { line in
                    LineMark(x: .value("Time", line.date), y: .value("°C", line.celsius), series: .value("Part", line.part))
                        .foregroundStyle(by: .value("Part", line.part))
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                }
                if let shown, hovered != nil {
                    RuleMark(x: .value("Time", shown.date)).foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1))
                }
            }
            .chartForegroundStyleScale(["CPU": Self.cpuColor, "GPU": Self.gpuColor])
            .chartLegend(.hidden)
            .chartXScale(domain: end.addingTimeInterval(-SystemMonitor.window)...end)
            .chartYScale(domain: low...high)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: .stride(by: (high - low) > 40 ? 20 : 10)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3])).foregroundStyle(Color.primary.opacity(0.12))
                    AxisValueLabel { if let celsius = value.as(Double.self) { Text(SystemCard.degrees(celsius)).font(.caption2) } }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let location) = phase, let frame = proxy.plotFrame.map({ geometry[$0] }),
                                  let date: Date = proxy.value(atX: location.x - frame.minX) else { hovered = nil; return }
                            hovered = samples.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }?.id
                        }
                }
            }
            .frame(height: 96)
            .accessibilityLabel("CPU and GPU temperatures over the last two minutes")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Hottest sensor: CPU 102° · GPU 85°", after how long ago it was while the graph is hovered.
    static func caption(_ reading: SystemSensors.Reading?, ago: String?) -> String {
        let parts = [reading?.cpuHottest.map { "CPU " + SystemCard.degrees($0) }, reading?.gpuHottest.map { "GPU " + SystemCard.degrees($0) }]
            .compactMap { $0 }
        let hottest = parts.isEmpty ? nil : "Hottest sensor: " + parts.joined(separator: " · ")
        let line = [ago, hottest].compactMap { $0 }.joined(separator: "  ·  ")
        return line.isEmpty ? "Averages of the CPU's and the GPU's sensors" : line
    }

    private func legend(_ part: String, _ color: Color, _ celsius: Double?) -> some View {
        HStack(spacing: 5) {
            Capsule().fill(color).frame(width: 12, height: 3)
            Text(part).foregroundStyle(.secondary)
            Text(celsius.map(SystemCard.degrees) ?? "–").fontWeight(.semibold).monospacedDigit()
        }
        .font(.callout)
    }

    private func fanList(_ fans: [SystemSensors.Fan]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label {
                    Text("Fans")
                } icon: {
                    SpinningFan(share: fans.filter { !$0.stopped }.map(\.share).max())
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Picker("Fans", selection: Binding(get: { control.manual }, set: { control.setManual($0) })) {
                    Text("Auto").tag(false)
                    Text("Manual").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                .help("Auto: macOS runs the fans; Nearloop doesn’t touch them. Manual: Nearloop sets their speed while it’s open.")
            }
            ForEach(Array(fans.enumerated()), id: \.offset) { index, fan in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        SpinningFan(share: fan.stopped ? nil : fan.share).font(.callout).foregroundStyle(fan.stopped ? .tertiary : .secondary)
                        Text(fans.count == 1 ? "Fan" : "Fan \(index + 1)").font(.callout)
                        Spacer()
                        Text(fan.stopped ? "Off" : "\(Int(fan.rpm).formatted()) RPM").font(.callout.weight(.semibold)).monospacedDigit()
                            .foregroundStyle(fan.stopped ? .secondary : .primary)
                    }
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(Color.accentColor).frame(width: max(fan.stopped ? 0 : 6, geometry.size.width * fan.share))
                        }
                    }
                    .frame(height: 5)
                }
                .help("Runs from \(Int(fan.minimum).formatted()) to \(Int(fan.maximum).formatted()) RPM")
            }
            if control.manual { manualControls(fans) }
        }
    }

    @ViewBuilder
    private func manualControls(_ fans: [SystemSensors.Fan]) -> some View {
        if control.needsApproval {
            VStack(alignment: .leading, spacing: 6) {
                Text("Allow Nearloop in the background in Login Items, and Manual starts.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Open Login Items") { control.openLoginItems() }.controlSize(.small)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "fan").imageScale(.small).foregroundStyle(.secondary)
                    Slider(value: $control.share, in: 0...1) { editing in
                        if !editing { control.setShare(control.share) }
                    }
                    .controlSize(.small)
                    // Sized for "100%" so the slider doesn't move as the number grows, and never wraps.
                    ZStack(alignment: .trailing) {
                        Text("100%").hidden()
                        Text(String(format: "%.0f%%", control.share * 100))
                    }
                    .font(.callout.weight(.semibold)).monospacedDigit().lineLimit(1).fixedSize()
                }
            }
        }
        if let problem = control.problem {
            Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A fan icon that turns while its fan runs, faster as the fan does: one of a few speeds by its share of the fan's
/// range, so a speed that drifts between readings doesn't make it jump. Still when the fan is stopped, and for
/// anyone who has Reduce Motion on.
struct SpinningFan: View {
    /// The fan's share of its range; nil when it's stopped.
    let share: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Turns a second at each speed: a quarter of the range, a half, three quarters, the top.
    static func turnsPerSecond(share: Double) -> Double {
        let level = max(1, min(4, Int((share * 4).rounded(.up))))
        return [0.6, 1.1, 1.7, 2.4][level - 1]
    }

    var body: some View {
        // The symbol gives the icon its size and baseline; the turning one is drawn over it.
        let turns = share.map(Self.turnsPerSecond) ?? 0
        let spinning = share != nil && !reduceMotion
        Image(systemName: "fan")
            .opacity(spinning ? 0 : 1)
            .overlay { if spinning { TurningFan(turnsPerSecond: turns) } }
            .accessibilityHidden(true)
    }
}

/// The turning fan, as a layer Core Animation rotates: the window server moves it, so it takes none of the app's own
/// time however fast it turns, where a SwiftUI animation would redraw the page for every frame.
private struct TurningFan: NSViewRepresentable {
    let turnsPerSecond: Double

    func makeNSView(context: Context) -> FanLayerView { FanLayerView() }
    func updateNSView(_ view: FanLayerView, context: Context) { view.turnsPerSecond = turnsPerSecond }

    final class FanLayerView: NSView {
        private let fan = CALayer()
        private var drawn: (size: CGSize, scale: CGFloat)?
        var turnsPerSecond = 0.0 { didSet { if turnsPerSecond != oldValue { turn() } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            fan.contentsGravity = .resizeAspect
            layer?.addSublayer(fan)
        }
        required init?(coder: NSCoder) { nil }

        override func layout() { super.layout(); draw() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); drawn = nil; draw() }
        override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); draw() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); draw(); turn() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func draw() {
            let scale = window?.backingScaleFactor ?? 2
            guard bounds.width > 0, bounds.height > 0, drawn?.size != bounds.size || drawn?.scale != scale else { return }
            drawn = (bounds.size, scale)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fan.bounds = CGRect(origin: .zero, size: bounds.size)
            fan.position = CGPoint(x: bounds.midX, y: bounds.midY)
            fan.contentsScale = scale
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let look = NSImage.SymbolConfiguration(pointSize: bounds.height, weight: .medium)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
                let image = NSImage(systemSymbolName: "fan", accessibilityDescription: nil)?.withSymbolConfiguration(look)
                fan.contents = image?.layerContents(forContentsScale: scale)
            }
            CATransaction.commit()
        }

        /// Turns at the current speed from wherever it is now.
        private func turn() {
            let now = (fan.presentation()?.value(forKeyPath: "transform.rotation.z") as? NSNumber)?.doubleValue ?? 0
            fan.removeAnimation(forKey: "turn")
            guard window != nil, turnsPerSecond > 0 else { return }
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = now
            spin.toValue = now - 2 * Double.pi
            spin.duration = 1 / turnsPerSecond
            spin.repeatCount = .infinity
            spin.isRemovedOnCompletion = false
            fan.add(spin, forKey: "turn")
        }
    }
}

/// Calls `start` when the view's window can be seen, and `stop` when it can't (closed, minimized, its app hidden,
/// on another Space or wholly behind other windows) or the view goes away. Each start has one stop.
private struct WhileSeen: NSViewRepresentable {
    let start: () -> Void
    let stop: () -> Void

    func makeNSView(context: Context) -> SeenView { SeenView(start: start, stop: stop) }
    func updateNSView(_ view: SeenView, context: Context) {}
    static func dismantleNSView(_ view: SeenView, coordinator: ()) { view.end() }

    final class SeenView: NSView {
        private let start: () -> Void, stop: () -> Void
        private var seen = false
        private var observer: NSObjectProtocol?

        init(start: @escaping () -> Void, stop: @escaping () -> Void) {
            (self.start, self.stop) = (start, stop)
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observer.map(NotificationCenter.default.removeObserver)
            observer = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.look() }
                }
            }
            look()
        }

        func end() {
            observer.map(NotificationCenter.default.removeObserver)
            observer = nil
            set(false)
        }

        private func look() { set(window?.occlusionState.contains(.visible) ?? false) }

        private func set(_ now: Bool) {
            guard now != seen else { return }
            seen = now
            if now { start() } else { stop() }
        }
    }
}

/// The System section's Show menu: the temperatures and the fans can each be hidden.
struct SystemShowMenu: View {
    @AppStorage(Prefs.showTemperaturesKey, store: Prefs.defaults) private var showTemperatures = true
    @AppStorage(Prefs.showFansKey, store: Prefs.defaults) private var showFans = true

    var body: some View {
        Menu {
            Toggle("Temperatures", isOn: $showTemperatures)
            Toggle("Fans", isOn: $showFans)
            Divider()
            Button("Turn Off Mac Monitoring") { Prefs.setMacMonitoring(false) }
        } label: {
            Label("Show", systemImage: "eye")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Show or hide the temperatures and the fans; a manual fan speed stays while they're hidden. Turning monitoring off removes this section, stops every reading and gives the fans back to macOS. Settings › General turns it back on.")
    }
}
