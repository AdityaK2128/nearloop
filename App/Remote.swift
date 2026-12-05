import AppKit
import CoreImage
import CryptoKit
import Foundation
import Network

/// A phone, tablet or computer paired with Remote Chat. Only a hash of its key is kept.
struct RemoteDevice: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var keyHash: String
    var added = Date()
    var lastSeen: Date?
    /// How it reached this Mac last time (`RemoteLink.rawValue`).
    var lastLink: String?
}

/// How a request reached Remote Chat, and so whether anyone between the device and this Mac could read it.
enum RemoteLink: String {
    /// From a Tailscale address: inside Tailscale's WireGuard tunnel, encrypted from the device to this Mac.
    case tailscale
    /// Through `tailscale serve` on this Mac: HTTPS from the device, inside the tunnel too.
    case tailscaleHTTPS
    /// From this Mac itself: it never left it.
    case thisMac
    /// From another network (Allow Other Networks): plain HTTP, readable by anyone on that network.
    case network

    var encrypted: Bool { self != .network }

    var title: String {
        switch self {
        case .tailscale: return "Encrypted by Tailscale"
        case .tailscaleHTTPS: return "Encrypted by Tailscale, over HTTPS"
        case .thisMac: return "On this Mac"
        case .network: return "Not encrypted"
        }
    }

    var detail: String {
        switch self {
        case .tailscale: return "Everything between this device and the Mac travels inside Tailscale’s WireGuard tunnel, so nobody on the way can read it. The browser says “Not Secure” only because it can’t see the tunnel."
        case .tailscaleHTTPS: return "HTTPS from this device, inside Tailscale’s WireGuard tunnel: encrypted twice."
        case .thisMac: return "This page is open on the Mac itself, so nothing leaves it."
        case .network: return "This device reached the Mac over the local network in plain HTTP, so anyone on that network could read your chats. Open the Tailscale address instead, or turn off Allow Other Networks on the Mac."
        }
    }

    /// How a request reached us: its connection's address, and on this Mac the address `tailscale serve` passes on.
    nonisolated static func of(_ connection: NWConnection, _ request: HTTPRequest) -> RemoteLink {
        if connection.isLoopback {
            let forwarded = request.header("X-Forwarded-For") ?? ""
            let client = forwarded.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            if request.header("Tailscale-User-Login") != nil || RemoteAccess.isTailscale(address: client) { return .tailscaleHTTPS }
            return .thisMac
        }
        guard case .hostPort(let host, _) = connection.endpoint else { return .network }
        return RemoteAccess.isTailscale(host) ? .tailscale : .network
    }
}

/// Where this Mac is on Tailscale: its address on the tailnet, and its MagicDNS name when Tailscale's command
/// line says it.
struct TailscaleAddress: Equatable {
    var ip: String
    var name: String?
}

/// Remote Chat: Nearloop's Chat as a web page for the user's own phone and other devices, served by this Mac on
/// their Tailscale network. Chats, images and files stay on this Mac, in the same history as the Chat page; a device
/// pairs once with a code shown here and keeps a key for every visit after.
@MainActor
final class RemoteAccess: ObservableObject {
    static let shared = RemoteAccess()

    @Published private(set) var enabled = Prefs.defaults.bool(forKey: "remoteEnabled")
    /// The port it listens on, while it does.
    @Published private(set) var listening: Int?
    @Published private(set) var error: String?
    @Published private(set) var devices: [RemoteDevice] = []
    /// The code a new device pairs with, and when it stops working.
    @Published private(set) var pairingCode: String?
    @Published private(set) var pairingUntil: Date?
    @Published private(set) var tailscale: TailscaleAddress?
    @Published var keepAwake = Prefs.defaults.object(forKey: "remoteKeepAwake") as? Bool ?? true {
        didSet { Prefs.defaults.set(keepAwake, forKey: "remoteKeepAwake"); if keepAwake { awakeUntil = nil }; updateAwake() }
    }
    /// Keep-awake for a while only (set here or from a device), when it isn't on all the time; and who asked.
    @Published var awakeUntil = Prefs.defaults.object(forKey: "remoteAwakeUntil") as? Date {
        didSet { Prefs.defaults.set(awakeUntil, forKey: "remoteAwakeUntil"); if awakeUntil == nil { awakeSetBy = nil }; updateAwake() }
    }
    @Published var awakeSetBy = Prefs.defaults.string(forKey: "remoteAwakeSetBy") {
        didSet { Prefs.defaults.set(awakeSetBy, forKey: "remoteAwakeSetBy") }
    }
    /// Keep-awake holds only while this Mac is plugged in (Macs with a battery).
    @Published var awakeOnlyOnPower = Prefs.defaults.bool(forKey: "remoteAwakeOnlyOnPower") {
        didSet { Prefs.defaults.set(awakeOnlyOnPower, forKey: "remoteAwakeOnlyOnPower"); updateAwake() }
    }
    /// On battery, keep-awake stops below this charge, in percent; 0 never.
    @Published var awakeBatteryFloor = Prefs.defaults.object(forKey: "remoteAwakeBatteryFloor") as? Int ?? 20 {
        didSet { Prefs.defaults.set(awakeBatteryFloor, forKey: "remoteAwakeBatteryFloor"); updateAwake() }
    }
    /// Devices may turn keep-awake on, off or on for a while.
    @Published var devicesControlAwake = Prefs.defaults.object(forKey: "remoteDevicesAwake") as? Bool ?? true {
        didSet { Prefs.defaults.set(devicesControlAwake, forKey: "remoteDevicesAwake") }
    }
    /// Devices may unload the loaded model.
    @Published var devicesUnload = Prefs.defaults.object(forKey: "remoteDevicesUnload") as? Bool ?? true {
        didSet { Prefs.defaults.set(devicesUnload, forKey: "remoteDevicesUnload") }
    }
    /// Devices see this Mac's battery, memory and disk.
    @Published var shareStatus = Prefs.defaults.object(forKey: "remoteShareStatus") as? Bool ?? true {
        didSet { Prefs.defaults.set(shareStatus, forKey: "remoteShareStatus") }
    }
    /// Devices are warned when something here needs attention.
    @Published var warnDevices = Prefs.defaults.object(forKey: "remoteWarnDevices") as? Bool ?? true {
        didSet { Prefs.defaults.set(warnDevices, forKey: "remoteWarnDevices") }
    }
    @Published private(set) var power = MacPower.read()
    /// Whether keep-awake holds this Mac awake now.
    @Published private(set) var awakeHeld = false
    /// Answers devices on any network, not only Tailscale's (a home Wi-Fi, say). Paired devices only, either way.
    @Published var otherNetworks = Prefs.defaults.bool(forKey: "remoteOtherNetworks") {
        didSet { Prefs.defaults.set(otherNetworks, forKey: "remoteOtherNetworks"); server?.otherNetworks = otherNetworks }
    }

    static let defaultPort = 8780
    static var port: Int { let v = Prefs.defaults.integer(forKey: "remotePort"); return (1024...65535).contains(v) ? v : defaultPort }
    /// Wrong codes a pairing code takes before it stops working.
    private static let guesses = 10
    private static let pairingMinutes = 10.0

    private var server: RemoteServer?
    private var awake: NSObjectProtocol?
    private var wrongGuesses = 0
    /// Files a device uploaded for the message it is writing, by ID, until it sends it.
    private var uploads: [UUID: (file: ChatFile, at: Date)] = [:]
    private var watcher: Task<Void, Never>?

    private static var devicesURL: URL { AppPaths.support.appendingPathComponent("remote-devices.json") }

    private init() {
        devices = (try? JSONDecoder().decode([RemoteDevice].self, from: Data(contentsOf: Self.devicesURL))) ?? []
    }

    // MARK: On and off

    func startIfEnabled() { if enabled { start() } }

    func setEnabled(_ on: Bool) {
        enabled = on
        Prefs.defaults.set(on, forKey: "remoteEnabled")
        on ? start() : stop()
    }

    private func start() {
        guard server == nil else { return }
        error = nil
        var port = Self.port
        if !ServerController.portFree(port) {
            // Another app has it: the next free port, kept from now on so a phone's saved address stays right.
            guard let free = ServerController.freePort(after: port, skipping: [Prefs.port, ImageSidecar.port]) else {
                error = "Port \(port) is in use and no free port was found after it."
                return
            }
            port = free
            Prefs.defaults.set(port, forKey: "remotePort")
        }
        do {
            let server = try RemoteServer(port: port, otherNetworks: otherNetworks)
            self.server = server
            listening = port
        } catch {
            self.error = error.localizedDescription
            return
        }
        updateAwake()
        // Tailscale may start, stop or change address while this is on, and the battery and a timed keep-awake
        // change what keep-awake does.
        watcher = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                if tick % 3 == 0 {
                    let found = await Task.detached { Self.findTailscale() }.value
                    guard let self else { return }
                    if self.tailscale != found { self.tailscale = found }
                }
                guard let self else { return }
                self.refreshPower()
                tick += 1
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func stop() {
        watcher?.cancel()
        watcher = nil
        server?.stop()
        server = nil
        listening = nil
        pairingCode = nil
        pairingUntil = nil
        updateAwake()
    }

    /// Reads the battery again, ends a timed keep-awake that is over, and holds or lets go accordingly.
    func refreshPower() {
        let now = MacPower.read()
        if power != now { power = now }
        if let until = awakeUntil, until <= Date() { awakeUntil = nil }
        updateAwake()
    }

    func updateAwake() {
        let wanted = server != nil && awakeAsked && awakeBlocked == nil
        if awakeHeld != wanted { awakeHeld = wanted }
        if wanted, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Nearloop Remote Chat is on")
        } else if !wanted, let activity = awake {
            ProcessInfo.processInfo.endActivity(activity)
            awake = nil
        }
    }

    // MARK: Addresses

    /// The address devices open: the Tailscale name, else its address, else this Mac's name on the local network.
    var address: String? {
        guard let listening else { return nil }
        if let tailscale { return "http://\(tailscale.name ?? tailscale.ip):\(listening)" }
        return ServerController.networkHost.map { "http://\($0):\(listening)" }
    }

    /// The address with the pairing code after "#", which the page reads and the browser never sends.
    var pairingURL: String? {
        guard let address, let pairingCode else { return nil }
        return "\(address)/#pair=\(pairingCode)"
    }

    /// The Mac's address on a Tailscale network: an interface address in 100.64.0.0/10, the range Tailscale gives
    /// out. Its MagicDNS name comes from Tailscale's command line, where one is installed.
    nonisolated static func findTailscale() -> TailscaleAddress? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var ip: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bytes = withUnsafeBytes(of: value) { Array($0) }
            if isTailscale(bytes) { ip = bytes.map(String.init).joined(separator: "."); break }
        }
        guard let ip else { return nil }
        return TailscaleAddress(ip: ip, name: magicDNSName())
    }

    nonisolated static func isTailscale(_ ipv4: [UInt8]) -> Bool {
        ipv4.count == 4 && ipv4[0] == 100 && ipv4[1] & 0xC0 == 64
    }

    /// Whether an address is one of Tailscale's: 100.64.0.0/10, or fd7a:115c:a1e0::/48.
    nonisolated static func isTailscale(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address): return isTailscale([UInt8](address.rawValue))
        case .ipv6(let address):
            if let v4 = address.asIPv4 { return isTailscale([UInt8](v4.rawValue)) }
            return [UInt8](address.rawValue).prefix(6) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        default: return false
        }
    }

    nonisolated static func isTailscale(address text: String) -> Bool {
        if let v4 = IPv4Address(text) { return isTailscale(.ipv4(v4)) }
        if let v6 = IPv6Address(text) { return isTailscale(.ipv6(v6)) }
        return false
    }

    /// "macbook.tail1234.ts.net" from `tailscale status --json`, by whichever Tailscale command line is installed.
    nonisolated private static func magicDNSName() -> String? {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              let result = try? Kapitsa.runSync(tool, ["status", "--json", "--peers=false"], timeout: 4), result.code == 0,
              let object = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any],
              let me = object["Self"] as? [String: Any], let name = me["DNSName"] as? String else { return nil }
        let clean = name.hasSuffix(".") ? String(name.dropLast()) : name
        return clean.isEmpty ? nil : clean
    }

    // MARK: Pairing

    /// A new six-digit code, good for ten minutes and for any number of devices until then.
    func newPairingCode() {
        pairingCode = String(format: "%06d", Int.random(in: 0...999_999))
        pairingUntil = Date().addingTimeInterval(Self.pairingMinutes * 60)
        wrongGuesses = 0
    }

    func endPairing() {
        pairingCode = nil
        pairingUntil = nil
    }

    func remove(_ device: RemoteDevice) {
        devices.removeAll { $0.id == device.id }
        saveDevices()
    }

    private func saveDevices() {
        try? FileManager.default.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(devices) {
            try? data.write(to: Self.devicesURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.devicesURL.path)
        }
    }

    private static func hash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// How large a body a request may send, from its head: anything up to the limit from a paired device; from
    /// anyone else (pairing included), only what a refusal or a pairing code needs.
    func bodyLimit(for head: HTTPRequest) -> Int {
        if head.method != "GET", head.header("X-Nearloop") != "1" { return 0 }
        guard let key = Self.cookie(head, "nearloop_remote"), !key.isEmpty,
              devices.contains(where: { $0.keyHash == Self.hash(key) }) else { return HTTPRequest.unprovenLimit }
        return HTTPRequest.bodyLimit
    }

    /// The answer to a request whose body was too large to read (`bodyLimit`): what `handle` would say without it.
    func refusal(of request: HTTPRequest) -> RemoteResponse {
        if request.method != "GET", request.header("X-Nearloop") != "1" { return .error(403, "Missing header.") }
        let path = URLComponents(string: "http://host" + request.target)?.path ?? "/"
        if bodyLimit(for: request) < HTTPRequest.bodyLimit, path != "/api/pair" { return .error(401, "This device isn’t paired.") }
        return .error(413, "That is too large to send.")
    }

    /// The paired device a request's key belongs to.
    private func device(for request: HTTPRequest, link: RemoteLink) -> RemoteDevice? {
        guard let key = Self.cookie(request, "nearloop_remote"), !key.isEmpty else { return nil }
        let hash = Self.hash(key)
        guard let index = devices.firstIndex(where: { $0.keyHash == hash }) else { return nil }
        if Date().timeIntervalSince(devices[index].lastSeen ?? .distantPast) > 60 || devices[index].lastLink != link.rawValue {
            devices[index].lastSeen = Date()
            devices[index].lastLink = link.rawValue
            saveDevices()
        }
        return devices[index]
    }

    private static func cookie(_ request: HTTPRequest, _ name: String) -> String? {
        for header in request.headers where header.name.caseInsensitiveCompare("Cookie") == .orderedSame {
            for part in header.value.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if pair.count == 2, pair[0] == name { return pair[1] }
            }
        }
        return nil
    }

    private func pair(_ body: [String: Any]) -> RemoteResponse {
        guard let code = pairingCode, let until = pairingUntil, Date() < until else {
            return .error(403, "Pairing isn’t open. On the Mac, open Nearloop › Remote Chat and click Pair a Device.")
        }
        guard (body["code"] as? String)?.trimmingCharacters(in: .whitespaces) == code else {
            wrongGuesses += 1
            if wrongGuesses >= Self.guesses { endPairing() }
            return .error(403, wrongGuesses >= Self.guesses ? "Too many wrong codes. Make a new code on the Mac." : "That code isn’t right.")
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let key = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let name = String(((body["name"] as? String) ?? "Device").prefix(40))
        devices.append(RemoteDevice(name: name, keyHash: Self.hash(key), lastSeen: Date()))
        saveDevices()
        var response = RemoteResponse.json(["ok": true])
        response.headers.append("Set-Cookie: nearloop_remote=\(key); Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict")
        return response
    }

    // MARK: Requests

    /// Answers one request from the web page.
    func handle(_ request: HTTPRequest, link: RemoteLink) async -> RemoteResponse {
        let components = URLComponents(string: "http://host" + request.target)
        let path = components?.path ?? "/"
        let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let method = request.method
        // Pages of other sites can send a POST here but not this header, so they can't act for a paired device.
        if method != "GET", request.header("X-Nearloop") != "1" { return .error(403, "Missing header.") }

        switch (method, path) {
        case ("GET", "/"), ("GET", "/index.html"): return RemoteResponse(type: "text/html; charset=utf-8", body: Data(RemoteWeb.html.utf8), headers: [RemoteWeb.policy])
        case ("GET", "/app.js"): return RemoteResponse(type: "text/javascript; charset=utf-8", body: Data(RemoteWeb.script.utf8))
        case ("GET", "/app.css"): return RemoteResponse(type: "text/css; charset=utf-8", body: Data(RemoteWeb.style.utf8))
        case ("GET", "/manifest.webmanifest"): return RemoteResponse(type: "application/manifest+json", body: RemoteWeb.manifest)
        case ("GET", "/icon.png"): return RemoteResponse(type: "image/png", body: Self.icon(180))
        case ("GET", "/icon-512.png"): return RemoteResponse(type: "image/png", body: Self.icon(512))
        case ("POST", "/api/pair"): return pair(Self.object(request.body))
        default: break
        }
        guard let device = device(for: request, link: link) else { return .error(401, "This device isn’t paired.") }
        let parts = path.split(separator: "/").map(String.init)  // ["api", "chats", id, action]
        let chat = ChatStore.shared

        switch (method, parts.count >= 2 ? parts[1] : "") {
        case ("GET", "state"):
            return .json(state(device))
        case ("POST", "settings"):
            let body = Self.object(request.body)
            if let on = body["webSearch"] as? Bool { chat.webSearch = on }
            if let level = (body["thinking"] as? String).flatMap(ThinkingLevel.init(rawValue:)) { chat.thinking = level }
            return .json(state(device))
        case ("POST", "model"):
            return await loadModel(Self.object(request.body)["id"] as? String ?? "")
        case ("POST", "awake"):
            guard devicesControlAwake else { return .error(403, "Keep awake can be changed only on the Mac (Remote Chat › Options).") }
            let body = Self.object(request.body)
            switch body["mode"] as? String {
            case "always": keepAwake = true
            case "off": keepAwake = false; awakeUntil = nil
            case "hours":
                guard let hours = (body["hours"] as? NSNumber)?.doubleValue, hours > 0, hours <= 24 else { return .error(400, "Hours must be from 1 to 24.") }
                keepAwake = false
                awakeSetBy = device.name
                awakeUntil = Date().addingTimeInterval(hours * 3600)
            default: return .error(400, "Unknown keep-awake mode.")
            }
            refreshPower()
            return .json(state(device))
        case ("POST", "unload"):
            guard devicesUnload else { return .error(403, "The model can be unloaded only on the Mac (Remote Chat › Options).") }
            let server = ServerController.shared
            guard server.owned else { return .error(409, "No model of Nearloop’s is loaded.") }
            guard chat.generating == nil else { return .error(409, "An answer is being written. Stop it first, then unload.") }
            guard BenchmarkRunner.shared.running == nil else { return .error(409, "A benchmark is running on the Mac. Wait for it to finish.") }
            server.stop()
            for _ in 0..<100 where server.owned { try? await Task.sleep(nanoseconds: 100_000_000) }
            return .json(state(device))
        case ("POST", "unpair"):
            remove(device)
            var response = RemoteResponse.json(["ok": true])
            response.headers.append("Set-Cookie: nearloop_remote=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict")
            return response
        case ("POST", "upload"):
            return await upload(request.body, name: query["name"] ?? "file")
        case ("GET", "images"):
            // /api/images/<chat>/<message>/<n>
            guard parts.count == 5, let conversation = conversation(parts[2]),
                  let message = conversation.messages.first(where: { $0.id.uuidString == parts[3] }),
                  let n = Int(parts[4]), message.images.indices.contains(n) else { return .error(404, "No such image.") }
            return RemoteResponse(type: "image/jpeg", body: message.images[n])
        case ("GET", "files"):
            // Only the files of chats a device may see (not locked ones), and uploads not yet sent.
            guard parts.count >= 3, let id = UUID(uuidString: parts[2]),
                  uploads[id] != nil || chat.deviceConversations.contains(where: { $0.messages.contains { $0.files?.contains { $0.id == id } == true } }),
                  let (name, data) = Attachments.contents(id: id, vaultKey: nil) else { return .error(404, "No such file.") }
            // A document someone attached is not Remote Chat's page: it never runs as one (Attachments.served),
            // and besides a PDF, which browsers show with their own viewer, it opens walled off from this site.
            let (type, inline) = Attachments.served(name)
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
            var headers = ["Content-Disposition: \(inline ? "inline" : "attachment"); filename*=UTF-8''\(encoded)"]
            if type != "application/pdf" { headers.append("Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; sandbox") }
            return RemoteResponse(type: type, body: data, headers: headers)
        case ("GET", "chats") where parts.count == 2:
            return .json(["chats": chat.deviceConversations.map { conversation -> [String: Any] in
                var entry: [String: Any] = ["id": conversation.id.uuidString, "title": conversation.title,
                                            "updated": conversation.updated.timeIntervalSince1970]
                if let origin = conversation.origin { entry["origin"] = ["device": origin.device, "platform": origin.platform] }
                return entry
            }])
        case ("GET", "chats") where parts.count == 3:
            guard let conversation = conversation(parts[2]) else { return .error(404, "No such chat.") }
            return .json(json(conversation, tail: false))
        case ("GET", "chats") where parts.count == 4 && parts[3] == "live":
            return await live(parts[2], since: query["sig"] ?? "")
        case ("POST", "chats") where parts.count == 4:
            return chatAction(parts[2], parts[3], Self.object(request.body), from: device)
        default:
            return .error(404, "Not found.")
        }
    }

    /// A chat a device may see: never a locked one.
    private func conversation(_ id: String) -> Conversation? {
        ChatStore.shared.deviceConversations.first { $0.id.uuidString == id }
    }

    private func chatAction(_ id: String, _ action: String, _ body: [String: Any], from device: RemoteDevice) -> RemoteResponse {
        let chat = ChatStore.shared
        let uuid = UUID(uuidString: id)
        // To a device, a locked chat isn't there.
        if let uuid, chat.isLocked(uuid) { return .error(404, "No such chat.") }
        switch action {
        case "send":
            if chat.busy { return .error(409, "A reply is being written already. Wait for it, or stop it.") }
            let images = ((body["images"] as? [String]) ?? []).compactMap { Data(base64Encoded: $0) }
                .compactMap { NSImage(data: $0) }.compactMap(ChatStore.jpeg(from:))
            let files = ((body["files"] as? [String]) ?? []).compactMap(UUID.init(uuidString:)).compactMap { uploads.removeValue(forKey: $0)?.file }
            let origin = ChatOrigin(device: device.name, platform: body["platform"] as? String ?? "other")
            guard let sent = chat.sendRemote(body["text"] as? String ?? "", images: images, files: files, into: uuid, origin: origin) else {
                return .error(400, "There’s nothing to send.")
            }
            return .json(["id": sent.uuidString])
        case "stop":
            if let uuid, chat.generating == uuid { chat.stop() }
        case "regenerate":
            guard !chat.busy, let uuid else { return .error(409, "A reply is being written already.") }
            chat.regenerate(in: uuid)
        case "continue":
            guard !chat.busy, let uuid else { return .error(409, "A reply is being written already.") }
            chat.continueReply(in: uuid)
        case "rename":
            if let uuid, let title = body["title"] as? String { chat.rename(uuid, to: title) }
        case "delete":
            if let uuid { chat.delete(uuid) }
        default:
            return .error(404, "Not found.")
        }
        return .json(["ok": true])
    }

    /// Waits up to 20 seconds for the conversation to change from `since`, then sends its latest turn.
    private func live(_ id: String, since: String) async -> RemoteResponse {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            guard let conversation = conversation(id) else { return .error(404, "No such chat.") }
            if signature(conversation) != since { return .json(json(conversation, tail: true)) }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        guard let conversation = conversation(id) else { return .error(404, "No such chat.") }
        return .json(json(conversation, tail: true))
    }

    private func signature(_ conversation: Conversation) -> String {
        var hasher = Hasher()
        hasher.combine(conversation.messages.count)
        hasher.combine(ChatStore.shared.generating == conversation.id)
        hasher.combine(conversation.title)
        for message in conversation.messages.suffix(12) {
            hasher.combine(message.text.count)
            hasher.combine(message.reasoning.count)
            hasher.combine(message.steps.count)
            hasher.combine(message.steps.filter(\.done).count)
            hasher.combine(message.error)
            hasher.combine(message.tokensPerSecond)
        }
        return String(hasher.finalize())
    }

    private func upload(_ data: Data, name: String) async -> RemoteResponse {
        guard !data.isEmpty else { return .error(400, "The file is empty.") }
        // Uploads never sent are let go after a day.
        for (id, upload) in uploads where Date().timeIntervalSince(upload.at) > 86_400 {
            Attachments.remove([upload.file])
            uploads[id] = nil
        }
        let result = await Task.detached { Result { try Attachments.read(data: data, name: name) } }.value
        switch result {
        case .success(let file):
            uploads[file.id] = (file, Date())
            return .json(Self.json(file))
        case .failure(let error):
            return .error(422, error.localizedDescription)
        }
    }

    private func loadModel(_ id: String) async -> RemoteResponse {
        let server = ServerController.shared
        guard let model = AppStore.shared.runnable.first(where: { ServerController.apiId(for: $0) == id }) else {
            return .error(404, "That model isn’t in the Library.")
        }
        if server.record?.modelPath == model.path { return .json(["ok": true]) }
        if ChatStore.shared.busy { return .error(409, "A reply is being written. Wait for it before changing models.") }
        if BenchmarkRunner.shared.running != nil { return .error(409, "A benchmark is running on the Mac. Wait for it to finish before changing models.") }
        do {
            if server.owned, server.phase == .ready {
                _ = try await server.load(onRequest: model)
            } else if server.canLoad, !server.running {
                guard ServerController.portFree(Prefs.port) else {
                    return .error(409, "Port \(Prefs.port) is in use by another app. Load the model on the Mac.")
                }
                guard try await AppStore.shared.startServer(model, context: Prefs.context(for: model), wanted: Prefs.port) else {
                    return .error(409, "The model wasn’t loaded.")
                }
            } else {
                return .error(409, "A model is loading or another server is running. Change models on the Mac.")
            }
        } catch {
            return .error(500, error.localizedDescription)
        }
        return .json(["ok": true])
    }

    // MARK: JSON for the page

    private func state(_ device: RemoteDevice) -> [String: Any] {
        let server = ServerController.shared, chat = ChatStore.shared
        var model: [String: Any] = ["phase": Self.phase(server.phase)]
        if let record = server.record {
            model["name"] = record.modelName
            if let loaded = AppStore.shared.model(at: record.modelPath) { model["id"] = ServerController.apiId(for: loaded) }
        }
        return [
            "device": device.name,
            "mac": Host.current().localizedName ?? "Mac",
            "model": model,
            "launching": AppStore.shared.launching as Any,
            "defaultModel": AppStore.shared.agentModel?.name as Any,
            "models": AppStore.shared.runnable.map { ["id": ServerController.apiId(for: $0), "name": $0.name, "gb": Double($0.size) / 1e9] },
            // A reply being written in a locked chat shows only that the Mac is busy.
            "generating": chat.generating.map { chat.isLocked($0) ? "elsewhere" : $0.uuidString } as Any,
            "readsImages": chat.imageSupport() as Any,
            "imageSidecar": ImageSidecar.enabled,
            "webSearch": chat.webSearch,
            "thinking": chat.thinking.rawValue,
            "thinkingLevels": ThinkingLevel.allCases.map { ["id": $0.rawValue, "title": $0.title, "detail": $0.detail] },
            "health": statusJSON(),
            "link": { () -> [String: Any] in
                let link = device.lastLink.flatMap(RemoteLink.init(rawValue:)) ?? .network
                return ["kind": link.rawValue, "encrypted": link.encrypted, "title": link.title, "detail": link.detail]
            }(),
        ]
    }

    private static func phase(_ phase: ServerController.Phase) -> String {
        switch phase {
        case .stopped: return "stopped"
        case .starting: return "starting"
        case .ready: return "ready"
        case .stopping: return "stopping"
        case .failed: return "failed"
        case .external: return "external"
        }
    }

    /// A conversation for the page, without tool results; `tail` sends only the turn since the last question,
    /// with `base`, the place of its first message among the rest.
    private func json(_ conversation: Conversation, tail: Bool) -> [String: Any] {
        let visible = conversation.messages.filter { $0.role != .tool }
        let start = tail ? (visible.lastIndex { $0.role == .user } ?? 0) : 0
        return [
            "id": conversation.id.uuidString,
            "title": conversation.title,
            "generating": ChatStore.shared.generating == conversation.id,
            "sig": signature(conversation),
            "base": start,
            "messages": visible[start...].map { json($0, in: conversation) },
            // The pictures a reply may show by itself (ChatStore.foundPictures); others become links.
            "pictures": Array(ChatStore.foundPictures(in: conversation)),
        ]
    }

    private func json(_ message: ChatMessage, in conversation: Conversation) -> [String: Any] {
        var out: [String: Any] = ["id": message.id.uuidString, "role": message.role.rawValue, "text": message.text]
        if !message.reasoning.isEmpty { out["reasoning"] = message.reasoning }
        if !message.images.isEmpty {
            out["images"] = message.images.indices.map { "/api/images/\(conversation.id.uuidString)/\(message.id.uuidString)/\($0)" }
        }
        if let files = message.files, !files.isEmpty { out["files"] = files.map(Self.json) }
        if !message.steps.isEmpty {
            out["steps"] = message.steps.map { step -> [String: Any] in
                var item: [String: Any] = ["kind": step.kind.rawValue, "subject": step.subject, "done": step.done]
                if let error = step.error { item["error"] = error }
                if !step.results.isEmpty { item["results"] = step.results.prefix(8).map { ["title": $0.title, "url": $0.url] } }
                if let images = step.images, !images.isEmpty { item["images"] = images.prefix(8).map { ["thumbnail": $0.thumbnail, "page": $0.page, "title": $0.title] } }
                if let text = step.text { item["text"] = text }
                return item
            }
        }
        if !message.toolCalls.isEmpty { out["calls"] = message.toolCalls.count }
        if let error = message.error { out["error"] = error }
        if let seconds = message.thinkingSeconds { out["thinkingSeconds"] = seconds }
        if let speed = message.tokensPerSecond { out["tokensPerSecond"] = speed }
        if let tokens = message.outputTokens { out["outputTokens"] = tokens }
        if message.cutOff == true { out["cutOff"] = true }
        if let note = message.contextNote { out["contextNote"] = note }
        if message.role == .assistant {
            let sources = ChatStore.sources(for: message, in: conversation)
            if !sources.isEmpty { out["sources"] = sources.map { ["title": $0.title, "url": $0.url, "host": $0.host] } }
        }
        return out
    }

    private static func json(_ file: ChatFile) -> [String: Any] {
        var out: [String: Any] = ["id": file.id.uuidString, "name": file.name, "kind": file.kind, "bytes": file.bytes, "url": "/api/files/\(file.id.uuidString)"]
        if let pages = file.pages { out["pages"] = pages }
        if file.scanned == true { out["scanned"] = true }
        return out
    }

    static func object(_ body: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
    }

    /// The app's icon as a PNG of `size` pixels, for the phone's Home Screen.
    private static var icons: [Int: Data] = [:]
    private static func icon(_ size: Int) -> Data {
        if let cached = icons[size] { return cached }
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSApp.applicationIconImage.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        let data = bitmap.representation(using: .png, properties: [:]) ?? Data()
        icons[size] = data
        return data
    }

    /// A QR code for `text`, sharp at `size` points.
    static func qrCode(_ text: String, size: CGFloat) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = (size * 2) / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: NSSize(width: size, height: size))
        image.addRepresentation(rep)
        return image
    }
}

/// What Remote Chat answers.
struct RemoteResponse {
    var status = 200
    var type = "application/json"
    var body = Data()
    var headers: [String] = []

    static func json(_ object: Any) -> RemoteResponse {
        RemoteResponse(body: (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8))
    }

    static func error(_ status: Int, _ message: String) -> RemoteResponse {
        var response = json(["error": message])
        response.status = status
        return response
    }
}

/// Remote Chat's listener: on every address, answering only this Mac, devices on Tailscale's network (and any
/// network, when the user allows that), one request per connection.
final class RemoteServer: @unchecked Sendable {
    let port: Int
    private let listener: NWListener
    private let queue = DispatchQueue(label: "nearloop.remote")
    private let lock = NSLock()
    private var _otherNetworks: Bool
    var otherNetworks: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _otherNetworks }
        set { lock.lock(); _otherNetworks = newValue; lock.unlock() }
    }

    init(port: Int, otherNetworks: Bool) throws {
        self.port = port
        _otherNetworks = otherNetworks
        guard let number = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw Kapitsa.Failure(errorDescription: "Port \(port) isn’t a valid port.")
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: number)
        let started = DispatchSemaphore(value: 0)
        var failure: NWError?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: started.signal()
            case .failed(let error), .waiting(let error): failure = error; started.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            guard self.allowed(connection) else { connection.cancel(); return }
            connection.start(queue: self.queue)
            Task { await self.serve(connection) }
        }
        listener.start(queue: queue)
        if started.wait(timeout: .now() + 5) == .timedOut || failure != nil {
            listener.cancel()
            throw Kapitsa.Failure(errorDescription: "Remote Chat couldn’t listen on port \(port)\(failure.map { ": \($0.localizedDescription)" } ?? "").")
        }
        listener.stateUpdateHandler = nil
    }

    func stop() { listener.cancel() }

    /// This Mac (Tailscale's own HTTPS proxy comes from here too), Tailscale's addresses, or anyone when allowed.
    private func allowed(_ connection: NWConnection) -> Bool {
        if connection.isLoopback || otherNetworks { return true }
        guard case .hostPort(let host, _) = connection.endpoint else { return false }
        return RemoteAccess.isTailscale(host)
    }

    private func serve(_ connection: NWConnection) async {
        defer { connection.cancel() }
        guard let request = try? await HTTPRequest.read(from: connection, limit: { head in
            await RemoteAccess.shared.bodyLimit(for: head)
        }) else { return }
        let response: RemoteResponse
        if request.chunked {
            response = .error(411, "Send a length.")
        } else if request.refused {
            response = await RemoteAccess.shared.refusal(of: request)
        } else {
            response = await RemoteAccess.shared.handle(request, link: RemoteLink.of(connection, request))
        }
        let reasons = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict",
                       411: "Length Required", 413: "Content Too Large", 422: "Unprocessable Content", 500: "Internal Server Error"]
        var head = "HTTP/1.1 \(response.status) \(reasons[response.status] ?? "Error")\r\n"
        head += "Content-Type: \(response.type)\r\nContent-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nConnection: close\r\n"
        for header in response.headers { head += header + "\r\n" }
        var data = Data((head + "\r\n").utf8)
        data.append(response.body)
        try? await connection.write(data, finish: true)
    }
}
