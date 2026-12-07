import AppKit
import SwiftUI

/// Remote Chat: turn it on, pair a phone, see the paired devices.
struct RemoteView: View {
    @ObservedObject var remote = RemoteAccess.shared
    @ObservedObject var server = ServerController.shared

    var body: some View {
        PageScaffold(title: "Remote Chat",
                     subtitle: "Chat with your models from your iPhone or any of your devices: from anywhere through Tailscale, or on your own Wi‑Fi without it. Chats, pictures and files stay on this Mac, in the same history as Chat.") {
            HowItWorks("How It Works", key: "remote", steps: [
                remote.network == .local
                    ? .init(symbol: "wifi", title: "Same Wi‑Fi",
                            text: "Connect your iPhone to the same Wi‑Fi as this Mac. Nothing to install. Chats aren’t encrypted on the way, so use a network you trust.")
                    : .init(symbol: "point.3.connected.trianglepath.dotted", title: "Tailscale",
                            text: "Install Tailscale on this Mac and your iPhone and sign in to the same account on both. It connects them privately, from anywhere. Or choose Wi‑Fi Only below."),
                .init(symbol: "power", title: "Turn It On",
                      text: remote.network == .local
                        ? "Turn on Remote Chat below. This Mac answers only devices on its own network, and only ones you pair."
                        : "Turn on Remote Chat below. This Mac answers only devices on your Tailscale network\(remote.network == .both ? " or its own Wi‑Fi" : ""), and only ones you pair."),
                .init(symbol: "qrcode", title: "Pair",
                      text: "Click Pair a Device and scan the code with your iPhone’s camera. Then Share › Add to Home Screen for an app icon."),
                .init(symbol: "bubble.left.and.text.bubble.right", title: "Chat",
                      text: "Send messages, photos and PDFs; search the web. The model runs here, and loads when you send if none is loaded."),
            ])
            statusCard
            if remote.listening != nil { healthCard }
            if remote.listening != nil { pairCard }
            devicesCard
            optionsCard
        }
    }

    // MARK: Status

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(get: { remote.enabled }, set: { remote.setEnabled($0) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Remote Chat").font(.title3.weight(.semibold))
                    Text(statusLine).font(.callout).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            if let error = remote.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            Divider()
            networkPicker
            if remote.listening != nil {
                Divider()
                if remote.network.usesTailscale {
                    if let tailscale = remote.tailscale {
                        addressRow(remote.network == .both ? "Tailscale" : "Address", remote.tailscaleAddress ?? "")
                        if tailscale.name != nil, let port = remote.listening { addressRow("Tailscale IP", "http://\(tailscale.ip):\(port)") }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Tailscale isn’t connected on this Mac", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            Text(remote.network == .both
                                 ? "Install Tailscale, sign in, and connect. Remote Chat finds it within a few seconds. Until then, devices on this Mac’s Wi‑Fi use the address below."
                                 : "Install Tailscale, sign in, and connect. Remote Chat finds it within a few seconds. Without Tailscale, choose Wi‑Fi Only to chat from devices on this Mac’s network.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Link("Get Tailscale", destination: URL(string: "https://tailscale.com/download")!).font(.callout)
                        }
                    }
                }
                if remote.network.usesLocal {
                    if let local = remote.localAddress {
                        addressRow(remote.network == .both ? "Wi‑Fi" : "Address", local)
                        if let ip = remote.localIPAddress, ip != local { addressRow("Wi‑Fi IP", ip) }
                    } else {
                        Label("This Mac isn’t on a local network.", systemImage: "wifi.slash").foregroundStyle(.orange)
                    }
                }
            }
        }
        .card()
    }

    /// Tailscale, both, or the local network only, with what each means; the last says plainly it isn't encrypted.
    private var networkPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Connect Over", selection: $remote.network) {
                ForEach(RemoteNetwork.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Label(remote.network.detail, systemImage: remote.network == .tailscale ? "lock.fill" : "lock.open.fill")
                .font(.callout)
                .foregroundStyle(remote.network == .local ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusLine: String {
        guard remote.enabled else { return "Off. Turn it on to chat from your other devices." }
        guard let port = remote.listening else { return "Couldn’t start." }
        let model = server.phase == .ready ? (server.record?.modelName).map { "\($0) is loaded." } : "No model is loaded; one loads when you send."
        return "On, port \(port). \(model ?? "")"
    }

    private func addressRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            Text(value).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).help("Copy")
        }
    }

    // MARK: Pairing

    private var pairCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Pair a Device", detail: "A code works for ten minutes, for any number of your devices.") {
                if remote.pairingCode == nil {
                    Button("Pair a Device") { remote.newPairingCode() }.buttonStyle(.borderedProminent)
                } else {
                    Button("Done") { remote.endPairing() }
                }
            }
            if remote.pairingCode != nil, remote.network == .both, remote.tailscaleAddress != nil, remote.localAddress != nil {
                Toggle("The Device Has Tailscale Connected", isOn: Binding(get: { remote.pairOver != .local },
                                                                            set: { remote.pairOver = $0 ? .tailscale : .local }))
                Text(remote.pairOver == .local
                     ? "The code is for this Mac’s Wi‑Fi address: the device must be on the same Wi‑Fi, and nothing is encrypted."
                     : "The code is for the Tailscale address: encrypted from anywhere, and straight over your Wi‑Fi when the device is on it. Turn this off if Tailscale isn’t installed and connected on the device.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if remote.pairingCode != nil, remote.pairingURL == nil {
                Label(remote.network.usesTailscale && !remote.network.usesLocal
                      ? "Connect Tailscale on this Mac first, or choose Wi‑Fi Only." : "This Mac isn’t on a local network.",
                      systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            if let code = remote.pairingCode, let url = remote.pairingURL {
                HStack(alignment: .top, spacing: 24) {
                    if let image = RemoteAccess.qrCode(url, size: 180) {
                        Image(nsImage: image).interpolation(.none).resizable().frame(width: 180, height: 180)
                            .padding(10).background(RoundedRectangle(cornerRadius: 12).fill(.white))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Scan with your iPhone’s camera.").font(.headline)
                        Text("Or open this address on the device and enter the code:").foregroundStyle(.secondary)
                        Text(remote.pairingAddress ?? "").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        if remote.pairingUnencrypted {
                            Label("Your iPhone must be on the same Wi‑Fi as this Mac. The code and your chats travel unencrypted: pair on a network you trust.",
                                  systemImage: "lock.open.fill")
                                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            if let ip = remote.localIPAddress, ip != remote.pairingAddress {
                                Text("If the name doesn’t open, use \(ip)").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                        Text(code.prefix(3) + " " + code.suffix(3)).font(.system(size: 34, weight: .semibold, design: .monospaced))
                        if let until = remote.pairingUntil {
                            Text("Works until \(until.formatted(date: .omitted, time: .shortened)).").font(.callout).foregroundStyle(.secondary)
                        }
                        Text("Added to the Home Screen, the page asks once more for a code: use this one.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .card()
    }

    // MARK: Devices

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Paired Devices", detail: remote.devices.isEmpty ? "None yet." : "Remove a device to sign it out.")
            ForEach(remote.devices) { device in
                HStack {
                    Image(systemName: symbol(device.name)).frame(width: 22).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(seen(device)).font(.caption).foregroundStyle(.secondary)
                        if let link = device.lastLink.flatMap(RemoteLink.init(rawValue:)) {
                            Label(link == .network ? "Last connected over the local network, not encrypted" : link.title,
                                  systemImage: link.encrypted ? "lock.fill" : "lock.open.fill")
                                .font(.caption).foregroundStyle(link.encrypted || remote.network == .local ? Color.secondary : Color.orange)
                                .help(link.detail)
                        }
                    }
                    Spacer()
                    Button("Remove") { remote.remove(device) }
                }
                if device.id != remote.devices.last?.id { Divider() }
            }
        }
        .card()
    }

    private func symbol(_ name: String) -> String {
        switch name {
        case "iPhone": return "iphone"
        case "iPad": return "ipad"
        case "Mac": return "laptopcomputer"
        default: return "desktopcomputer"
        }
    }

    private func seen(_ device: RemoteDevice) -> String {
        let added = "Paired \(device.added.formatted(date: .abbreviated, time: .omitted))"
        guard let last = device.lastSeen else { return added }
        return added + " · last used \(last.formatted(.relative(presentation: .named)))"
    }

    // MARK: Options

    // MARK: This Mac

    /// This Mac as a device far away sees it: power, keep-awake, memory, and what needs attention.
    private var healthCard: some View {
        // Memory and pressure change on their own, so it reads them again every few seconds.
        TimelineView(.periodic(from: .now, by: 5)) { _ in healthContent }
    }

    private var healthContent: some View {
        let notices = remote.notices()
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "This Mac", detail: notices.contains { $0.attention } ? "Needs attention." : nil)
            Text([remote.power.summary,
                  remote.awakeHeld ? "kept awake" : "may sleep when idle",
                  String(format: "%.0f GB of %.0f GB memory free", SystemMemory.availableGB(), SystemMemory.totalGB)]
                .joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
            ForEach(notices, id: \.text) { notice in
                Label(notice.text, systemImage: notice.attention ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.callout).foregroundStyle(notice.attention ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .card()
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Keep Awake")
            Toggle("Keep This Mac Awake While Remote Chat Is On", isOn: $remote.keepAwake)
            if !remote.keepAwake {
                HStack(spacing: 8) {
                    if let until = remote.awakeUntil, until > Date() {
                        Text("Awake until \(until.formatted(date: .omitted, time: .shortened))" + (remote.awakeSetBy.map { ", as \($0) asked" } ?? ""))
                            .font(.callout)
                        Button("End") { remote.awakeUntil = nil }
                    } else {
                        Text("Or for a while:").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach([1, 3, 8], id: \.self) { hours in
                        Button("\(hours) h") { remote.awakeSetBy = nil; remote.awakeUntil = Date().addingTimeInterval(Double(hours) * 3600) }
                    }
                }
            }
            if remote.power.hasBattery {
                Toggle("Only While Plugged In", isOn: $remote.awakeOnlyOnPower)
                Picker("On Battery, Let It Sleep Below", selection: $remote.awakeBatteryFloor) {
                    Text("Never").tag(0)
                    ForEach([10, 20, 30, 50], id: \.self) { Text("\($0)%").tag($0) }
                }
                .fixedSize()
                .disabled(remote.awakeOnlyOnPower)
            }
            Toggle("Let Devices Change Keep Awake", isOn: $remote.devicesControlAwake)
            Text("The display can still sleep. A MacBook sleeps when its lid is closed whatever this says, unless it is plugged in with an external display; leave the lid open and plugged in while you’re out.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            SectionHeader(title: "Devices")
            Toggle("Show This Mac’s Battery, Memory and Disk on Devices", isOn: $remote.shareStatus)
            Toggle("Warn Devices When Something Needs Attention", isOn: $remote.warnDevices)
            Toggle("Let Devices Unload the Model", isOn: $remote.devicesUnload)
            Text("Warnings cover keep-awake not holding, a low battery, memory pressure, heat and a nearly full startup disk.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if remote.network.usesTailscale, let name = remote.tailscale?.name, let port = remote.listening {
                Divider()
                Text("HTTPS (optional)").font(.headline)
                Text("For an address that starts with https, run this once in Terminal, then open https://\(name) on your devices:")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "tailscale serve --bg \(port)").font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            }
        }
        .card()
    }
}
