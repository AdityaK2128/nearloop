import AppKit
import CryptoKit
import Foundation
import Security

/// Updating Splash, the optional second engine, from Settings › Engine, as an installed Kapitsa is updated there:
/// GitHub's latest release of incoai/splash says whether a newer one is out and what it brings. The Splash app is
/// updated as its own updater (Sparkle) would: the release's disk image is downloaded, checked against the release's
/// SHA256SUMS, and its app installed only when it is Splash, newer, accepted by Gatekeeper and signed by the same
/// developer as the installed copy; the old copy goes to the Trash. A Homebrew install gets `brew upgrade`.
enum SplashUpdate {
    static let repository = "incoai/splash"
    static let appIdentifier = "ai.inco.splash"

    struct Release: Equatable {
        let version: String
        let published: Date?
        let notes: [String]
        let page: URL
        let dmg: URL?
        let sums: URL?
        /// The disk image `dmg` names, with its size: Nearloop's own install takes Splash's engine from its app.
        var image: Asset? = nil
        /// The Splash app's update feed, which says which macOS a release needs.
        var appcast: URL? = nil
        /// The engine's device rules at this release's tag, which say which GPU it needs (`SplashInstall.requiredGPUFamily`).
        var engineSource: URL? = nil
    }

    struct Asset: Equatable {
        let name: String
        let url: URL
        let size: Int64
    }

    enum Check: Equatable {
        case upToDate(String)
        case available(Release)
        case unknown(String)
    }

    /// How the runtime in use was installed, which decides how it is updated.
    enum Install: Equatable {
        case app(URL)
        case homebrew(brew: String, formula: String)
        /// Installed by Nearloop itself (`SplashInstall`).
        case nearloop
        /// The unofficial M1/M2 build (`SplashPort`): it updates from its own releases, not Splash's.
        case port
        case other

        /// Splash's own build, which Nearloop updates from Splash's releases.
        var isOfficial: Bool {
            switch self {
            case .app, .homebrew, .nearloop: return true
            case .port, .other: return false
            }
        }
    }

    static func install(of runtime: Splash.Runtime) -> Install {
        if SplashPort.isPort(version: runtime.version) { return .port }
        if SplashInstall.owns(runtime.root) { return .nearloop }
        let path = runtime.root.resolvingSymlinksInPath().path
        if let range = path.range(of: ".app/Contents/") {
            let app = URL(fileURLWithPath: String(path[..<range.lowerBound]) + ".app")
            let identity = (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleIdentifier"] as? String
            // The update itself checks the app is Splash's before replacing it.
            return identity == SplashPort.appIdentifier ? .port : .app(app)
        }
        if path.hasPrefix(SplashPort.folder.resolvingSymlinksInPath().path + "/") { return .port }
        if let cellar = path.range(of: "/Cellar/splash/") {
            let prefix = String(path[..<cellar.lowerBound])
            let version = path[cellar.upperBound...].split(separator: "/").first.map(String.init) ?? ""
            let receipt = (try? String(contentsOfFile: "\(prefix)/Cellar/splash/\(version)/INSTALL_RECEIPT.json", encoding: .utf8)) ?? ""
            return .homebrew(brew: prefix + "/bin/brew", formula: receipt.contains("\"homebrew/core\"") ? "splash" : "incoai/tap/splash")
        }
        return .other
    }

    // MARK: Checking

    /// The latest release, as GitHub's API gives it.
    static func latest(of repository: String = repository) async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Kapitsa.Failure(errorDescription: "GitHub answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return try parse(data, repository: repository)
    }

    static func parse(_ data: Data, repository: String = repository) throws -> Release {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String, let page = (json["html_url"] as? String).flatMap(URL.init(string:)) else {
            throw Kapitsa.Failure(errorDescription: "GitHub’s answer wasn’t a release")
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let files = (json["assets"] as? [[String: Any]] ?? []).compactMap { asset -> Asset? in
            guard let name = asset["name"] as? String, let url = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
            return Asset(name: name, url: url, size: (asset["size"] as? NSNumber)?.int64Value ?? 0)
        }
        let assets = files.map { ($0.name, $0.url) }
        // The disk image named for this version (Splash-1.7.7.dmg), else the one any version has (Splash.dmg).
        let dmg = assets.first { $0.0 == "Splash-\(version).dmg" }?.1 ?? assets.first { $0.0.hasSuffix(".dmg") }?.1
        return Release(version: version, published: (json["published_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                       notes: notes(json["body"] as? String ?? ""), page: page, dmg: dmg,
                       sums: assets.first { $0.0 == "SHA256SUMS" }?.1,
                       image: files.first { $0.url == dmg },
                       appcast: assets.first { $0.0 == "appcast.xml" }?.1,
                       engineSource: URL(string: "https://raw.githubusercontent.com/\(repository)/\(tag)/runtime/metal/DeviceCapabilities.cpp"))
    }

    /// The release notes' points, a line each: each bullet's first sentence, without Markdown.
    static func notes(_ body: String, limit: Int = 6) -> [String] {
        var lines: [String] = []
        for line in body.split(whereSeparator: \.isNewline) {
            var text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("- ") || text.hasPrefix("* ") else { continue }
            text = String(text.dropFirst(2))
            // [words](link) → words; **bold**, `code` → plain.
            text = text.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            if let end = text.range(of: #"\.\s"#, options: .regularExpression) { text = String(text[..<end.lowerBound]) + "." }
            text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { lines.append(text) }
            if lines.count == limit { break }
        }
        return lines
    }

    static func check(_ runtime: Splash.Runtime) async -> Check {
        switch install(of: runtime) {
        case .port: return .upToDate("Updated from its own releases, not through Nearloop")
        case .other: return .upToDate("Update it the way it was installed")
        default: break
        }
        do {
            let release = try await latest()
            return Updater.isNewer(release.version, than: runtime.version) ? .available(release) : .upToDate("Up to date: \(runtime.version)")
        } catch {
            return .unknown("Could not check: \(error.localizedDescription)")
        }
    }

    // MARK: Updating

    /// Updates the runtime in use to `release`; what the Engine pane says after. `step` names each stage.
    static func update(_ runtime: Splash.Runtime, to release: Release, step: @escaping @Sendable (String) -> Void) async throws -> String {
        if await MainActor.run(body: { ServerController.shared.engine == .splash && ServerController.shared.owned }) {
            throw Kapitsa.Failure(errorDescription: "A Splash model is loaded: stop it first.")
        }
        switch install(of: runtime) {
        case .app(let app):
            try await updateApp(app, to: release, step: step)
        case .homebrew(let brew, let formula):
            guard FileManager.default.isExecutableFile(atPath: brew) else {
                throw Kapitsa.Failure(errorDescription: "This Splash is Homebrew's, and there is no \(brew) to update it with.")
            }
            step("Running brew upgrade \(formula)…")
            var env = Kapitsa.environment()
            env["HOMEBREW_NO_ENV_HINTS"] = "1"; env["HOMEBREW_NO_COLOR"] = "1"; env["HOMEBREW_NO_EMOJI"] = "1"; env["NONINTERACTIVE"] = "1"
            let result = try Kapitsa.runSync(brew, ["upgrade", formula], env: env, timeout: 900)
            guard result.code == 0 else {
                let last = result.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                throw Kapitsa.Failure(errorDescription: "brew upgrade failed (exit \(result.code)): \(last)")
            }
        case .nearloop:
            _ = try await SplashInstall.install(release, step: { words, _ in step(words) })
        case .port:
            throw Kapitsa.Failure(errorDescription: "This is the unofficial M1/M2 build of Splash: update it from its own releases.")
        case .other:
            throw Kapitsa.Failure(errorDescription: "This Splash wasn’t installed as the app or with Homebrew, so update it the way it was installed.")
        }
        let now = Splash.findRuntime()?.version ?? runtime.version
        return now == runtime.version ? "Still \(now)" : "Updated to \(now)"
    }

    private static func updateApp(_ app: URL, to release: Release, step: @escaping @Sendable (String) -> Void) async throws {
        guard let dmg = release.dmg else { throw Kapitsa.Failure(errorDescription: "Splash \(release.version) has no disk image to install.") }
        guard let team = Updater.signingTeam(of: app) else {
            throw Kapitsa.Failure(errorDescription: "The installed Splash isn’t signed by a developer, so there is nothing to check an update against.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-splash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        step("Downloading Splash \(release.version)…")
        let (downloaded, response) = try await URLSession.shared.download(from: dmg)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Kapitsa.Failure(errorDescription: "The download failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        let image = folder.appendingPathComponent("Splash.dmg")
        try FileManager.default.moveItem(at: downloaded, to: image)

        step("Checking the download…")
        try await verifyChecksum(of: image, named: dmg.lastPathComponent, in: release)

        step("Checking the app…")
        let staged = try stage(image, in: folder, beside: app, team: team, newerThan: version(of: app))
        var keepStaged = false
        defer { if !keepStaged { try? FileManager.default.removeItem(at: staged) } }

        // Splash's own server runs from the app: it is quit for the swap, and opened again after.
        let running = await MainActor.run { NSRunningApplication.runningApplications(withBundleIdentifier: appIdentifier) }
        if !running.isEmpty {
            step("Quitting Splash…")
            await MainActor.run { running.forEach { $0.terminate() } }
            for _ in 0..<150 where running.contains(where: { !$0.isTerminated }) { try await Task.sleep(nanoseconds: 100_000_000) }
            guard running.allSatisfy(\.isTerminated) else { throw Kapitsa.Failure(errorDescription: "Splash didn’t quit. Quit it, then update again.") }
        }

        step("Installing…")
        var trashed: NSURL?
        try FileManager.default.trashItem(at: app, resultingItemURL: &trashed)
        do {
            try FileManager.default.moveItem(at: staged, to: app)
            keepStaged = true
        } catch {
            if let trashed = trashed as URL? { try? FileManager.default.moveItem(at: trashed, to: app) }
            throw error
        }
        // Launch Services' record of the app followed the old copy to the Bin: the new one is made known at once, or
        // until Splash is next opened it would look as if there were no Splash app (and an older Splash, Homebrew's
        // say, would be taken for the one in use).
        LSRegisterURL(app as CFURL, true)
        Prefs.splashAppPath = app.standardizedFileURL.path
        if !running.isEmpty {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        }
    }

    /// The file's SHA-256 as a SHA256SUMS list gives it (`<hex>  <name>`, or `<hex> *<name>` for binary mode).
    /// Checks a download against the checksums its release publishes: they must be there, list it by `name`, and match.
    /// Anything less refuses it: a download that can't be checked can't be taken for what Splash published.
    static func verifyChecksum(of file: URL, named name: String, in release: Release) async throws {
        guard let sums = release.sums else {
            throw Kapitsa.Failure(errorDescription: "Splash \(release.version) publishes no checksums, so its download wasn’t installed.")
        }
        let (data, response) = try await URLSession.shared.data(from: sums)
        // A web address must have answered; a file (the tests') has no status to read.
        guard (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true,
              let expected = checksum(in: String(decoding: data, as: UTF8.self), for: name) else {
            throw Kapitsa.Failure(errorDescription: "Splash’s published checksum for the download couldn’t be read, so it wasn’t installed. Try again later.")
        }
        guard try sha256(of: file) == expected else {
            throw Kapitsa.Failure(errorDescription: "The download doesn’t match Splash’s published checksum, so it wasn’t installed.")
        }
    }

    static func checksum(in sums: String, for name: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2, fields[0].count == 64,
                  fields.dropFirst().joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "*")) == name else { continue }
            return fields[0].lowercased()
        }
        return nil
    }

    static func version(of app: URL) -> String {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Mounts the disk image, checks the app inside, and copies it beside the installed one, ready to swap in.
    static func stage(_ image: URL, in folder: URL, beside app: URL, team: String, newerThan current: String) throws -> URL {
        let mount = folder.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = try Kapitsa.runSync("/usr/bin/hdiutil", ["attach", image.path, "-nobrowse", "-readonly", "-noautoopen", "-quiet", "-mountpoint", mount.path], timeout: 120)
        guard attach.code == 0 else { throw Kapitsa.Failure(errorDescription: "The downloaded disk image couldn’t be opened. It may be damaged; try again.") }
        defer { _ = try? Kapitsa.runSync("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"], timeout: 60) }
        guard let name = try FileManager.default.contentsOfDirectory(atPath: mount.path).first(where: { $0.hasSuffix(".app") }) else {
            throw Kapitsa.Failure(errorDescription: "The disk image doesn’t contain the Splash app.")
        }
        let candidate = mount.appendingPathComponent(name)
        try verify(candidate, team: team, newerThan: current)
        let staged = app.deletingLastPathComponent().appendingPathComponent(".Splash-update.app")
        try? FileManager.default.removeItem(at: staged)
        let copy = try Kapitsa.runSync("/usr/bin/ditto", [candidate.path, staged.path], timeout: 600)
        guard copy.code == 0 else {
            throw Kapitsa.Failure(errorDescription: "Nearloop couldn’t write to \(app.deletingLastPathComponent().path). Update in the Splash app instead (Splash › Check for Updates).")
        }
        // The copy must still be the app that was checked.
        try verify(staged, team: team, newerThan: current)
        return staged
    }

    /// The candidate must be Splash, newer than `current`, signed by `team` (the installed copy's developer) and
    /// accepted by Gatekeeper (notarized).
    static func verify(_ candidate: URL, team: String, newerThan current: String) throws {
        let info = NSDictionary(contentsOf: candidate.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        guard info["CFBundleIdentifier"] as? String == appIdentifier else {
            throw Kapitsa.Failure(errorDescription: "The download isn’t Splash, so it wasn’t installed.")
        }
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        guard Updater.isNewer(version, than: current) else {
            throw Kapitsa.Failure(errorDescription: "The download is Splash \(version), which isn’t newer than \(current), so it wasn’t installed.")
        }
        try signedBySplash(candidate, team: team)
    }

    /// Splash's app must be signed with a Developer ID, by `team` when one is named (the developer of the copy it
    /// replaces), every part of it intact, and accepted by Gatekeeper, which means Apple notarized it. The team.
    @discardableResult
    static func signedBySplash(_ app: URL, team: String?) throws -> String {
        guard let signer = developerTeam(of: app, identifier: appIdentifier, team: team) else {
            throw Kapitsa.Failure(errorDescription: "The download isn’t signed by Splash’s developer, so it wasn’t installed.")
        }
        let assessed = try Kapitsa.runSync("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path], timeout: 300)
        guard assessed.code == 0 else {
            throw Kapitsa.Failure(errorDescription: "Gatekeeper doesn’t accept the download, so it wasn’t installed.")
        }
        return signer
    }

    /// The developer of a Splash app already on this Mac, when that app is validly signed as Splash: Nearloop's first
    /// install of the engine must come from the same one, as an update of the app must.
    static func installedAppTeam() -> String? {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: appIdentifier).lazy
            .compactMap { developerTeam(of: $0, identifier: appIdentifier, team: nil) }.first
    }

    /// The team whose Developer ID signed `code` (an app, with all it holds, or one program), when it is validly so
    /// signed: with `identifier` when one is named, and by `team` when one is named. Nil otherwise.
    static func developerTeam(of code: URL, identifier: String?, team: String?) -> String? {
        // Apple's anchor, a Developer ID intermediate and a Developer ID Application leaf: what Developer ID means.
        var text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        if let identifier { text += " and identifier \"\(identifier)\"" }
        if let team { text += " and certificate leaf[subject.OU] = \"\(team)\"" }
        var requirement: SecRequirement?
        var signed: SecStaticCode?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(code as CFURL, [], &signed) == errSecSuccess, let signed,
              SecStaticCodeCheckValidity(signed, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode), requirement) == errSecSuccess
        else { return nil }
        return Updater.signingTeam(of: code)
    }
}
