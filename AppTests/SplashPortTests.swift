import Foundation

/// The unofficial M1/M2 build of Splash (`SplashPort`) and a Splash folder picked in Settings › Engine: finding them
/// where their installers put them, preferring official Splash where it runs, and never updating the port.
enum SplashPortTests {
    static func runtime(_ root: String, _ version: String) -> Splash.Runtime {
        Splash.Runtime(root: URL(fileURLWithPath: root), version: version)
    }

    /// An app bundle with `identifier`, holding a Splash engine where the app keeps it.
    static func fakeApp(in folder: URL, name: String, identifier: String, version: String) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app")
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        _ = try SplashInstallTests.fakeEngine(in: resources, name: "splash", version: version)
        return app
    }

    /// A Splash engine folder whose report lists one family and whose engine's device check passes or refuses as
    /// an M3-only Splash does on an M1.
    static func engineThatChecks(in folder: URL, name: String, version: String, runsHere: Bool) throws -> Splash.Runtime {
        let root = try SplashInstallTests.fakeEngine(in: folder, name: name, version: version)
        let python = root.appendingPathComponent("python/bin/python3")
        try Data("#!/bin/sh\necho '{\"Muse-Glimmer-1.5-30B\": {\"context_tokens\": 1048576}}'\n".utf8).write(to: python)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("engine"), withIntermediateDirectories: true)
        let engine = root.appendingPathComponent("engine/splash")
        let refusal = "echo 'error: Splash needs Apple GPU family 9 or newer (M3 or later) on macOS 26.4 or newer; this Mac has Apple M2 Max (Apple GPU family 8) on macOS 26.4.0 (apple_gpu_family_9_required)' >&2; exit 3"
        try Data("#!/bin/sh\n[ \"$1\" = device-check ] && { \(runsHere ? "exit 0" : refusal); }\nexit 0\n".utf8).write(to: engine)
        for file in [python, engine] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        return Splash.Runtime(root: root, version: version)
    }

    static let all: [Test] = [
        Test(name: "splash port: the engine's own device check decides, since the family report lists families on any Mac") {
            let folder = try SplashInstallTests.scratch()
            defer { try? FileManager.default.removeItem(at: folder) }
            let official = try engineThatChecks(in: folder, name: "official", version: "1.9.0", runsHere: false)
            let port = try engineThatChecks(in: folder, name: "port", version: "1.8.2-m1.1", runsHere: true)
            try expect(Splash.deviceProblem(of: official)?.contains("apple_gpu_family_9_required") == true, "the official engine's refusal")
            try expect(Splash.families(of: official).isEmpty, "a Splash that can't run here serves nothing")
            try expect(Splash.deviceProblem(of: port) == nil && !Splash.families(of: port).isEmpty, "the port runs")
            try expectEqual(Splash.pick([official, port]) { !Splash.families(of: $0).isEmpty }?.version, "1.8.2-m1.1", "the port is used")
        },
        Test(name: "splash port: a device check's answer") {
            try expect(Splash.deviceProblem(exit: 0, output: "") == nil, "passed")
            try expect(Splash.deviceProblem(exit: 64, output: "error: unknown command device-check") == nil, "an older engine without it")
            try expectEqual(Splash.deviceProblem(exit: 3, output: "error: Splash needs Apple GPU family 9 or newer\n"), "Splash needs Apple GPU family 9 or newer", "its reason")
            try expect(Splash.deviceProblem(exit: 3, output: "") != nil, "a refusal without words")
        },
        Test(name: "splash port: told apart by its release numbers") {
            try expect(SplashPort.isPort(version: "1.8.2-m1"), "1.8.2-m1")
            try expect(SplashPort.isPort(version: "1.8.2-m1.1"), "1.8.2-m1.1")
            try expect(!SplashPort.isPort(version: "1.9.0"), "official")
            try expect(!SplashPort.isPort(version: "1.8.2-rc1"), "another suffix")
        },
        Test(name: "splash port: the folder its splash-m1 command runs") {
            let script = """
            #!/bin/sh
            export PYTHONDONTWRITEBYTECODE=1
            exec "/Users/me/Library/Application Support/Splash-M1/current/python/bin/python3" -u "/Users/me/Library/Application Support/Splash-M1/current/install/launcher.py" "$@"
            """
            try expectEqual(SplashPort.root(inCommand: script), "/Users/me/Library/Application Support/Splash-M1/current", "from the exec line")
            try expect(SplashPort.root(inCommand: "#!/bin/sh\necho hi\n") == nil, "not a splash-m1 command")
        },
        Test(name: "splash port: official Splash is tried first whatever the version, a picked folder before both") {
            let official = runtime("/Applications/Splash.app/Contents/Resources/splash", "1.8.2")
            let olderOfficial = runtime("/opt/homebrew/Cellar/splash/1.8.0/libexec", "1.8.0")
            let port = runtime("/Users/me/Library/Application Support/Splash-M1/1.8.2-m1.1", "1.8.2-m1.1")
            let isOfficial: (Splash.Runtime) -> Bool = { !SplashPort.isPort(version: $0.version) }
            let ordered = Splash.preferred([port, olderOfficial, official], chosen: nil, official: isOfficial)
            try expectEqual(ordered.map(\.version), ["1.8.2", "1.8.0", "1.8.2-m1.1"], "official newest first, then the port")
            let picked = Splash.preferred([port, olderOfficial, official], chosen: olderOfficial.root, official: isOfficial)
            try expectEqual(picked.first?.version, "1.8.0", "the folder picked in Settings comes first")
        },
        Test(name: "splash port: used when the official Splash can't run on this Mac, as on an M1 or M2") {
            let official = runtime("/Applications/Splash.app/Contents/Resources/splash", "1.9.0")
            let port = runtime("/Users/me/Library/Application Support/Splash-M1/1.8.2-m1.1", "1.8.2-m1.1")
            try expectEqual(Splash.pick([official, port]) { $0 == port }?.version, "1.8.2-m1.1", "M1/M2: the port runs")
            try expectEqual(Splash.pick([official, port]) { _ in true }?.version, "1.9.0", "M3 or newer: official")
            try expectEqual(Splash.pick([official, port]) { _ in false }?.version, "1.9.0", "neither runs: the official one says why")
            var asked = false
            try expectEqual(Splash.pick([port]) { _ in asked = true; return false }?.version, "1.8.2-m1.1", "only one")
            try expect(!asked, "with one Splash nothing is run to ask")
        },
        Test(name: "splash port: a picked folder is read as the app, Homebrew's folder or a current link") {
            let folder = try SplashInstallTests.scratch()
            defer { try? FileManager.default.removeItem(at: folder) }
            let plain = try SplashInstallTests.fakeEngine(in: folder, name: "plain", version: "1.8.2")
            try expectEqual(Splash.runtimeRoot(picked: plain)?.lastPathComponent, "plain", "the engine folder itself")
            let app = try fakeApp(in: folder, name: "Splash", identifier: SplashPort.appIdentifier, version: "1.8.2-m1.1")
            try expectEqual(Splash.runtimeRoot(picked: app)?.path, app.appendingPathComponent(Splash.appRuntime).standardizedFileURL.path, "an app")
            let installs = folder.appendingPathComponent("Splash-M1")
            let version = try SplashInstallTests.fakeEngine(in: installs, name: "1.8.2-m1.1", version: "1.8.2-m1.1")
            try FileManager.default.createSymbolicLink(atPath: installs.appendingPathComponent("current").path, withDestinationPath: "1.8.2-m1.1")
            try expectEqual(Splash.runtimeRoot(picked: installs)?.resolvingSymlinksInPath().path, version.resolvingSymlinksInPath().path, "its install folder")
            try expect(Splash.runtimeRoot(picked: folder.appendingPathComponent("nothing")) == nil, "not a Splash")
        },
        Test(name: "splash port: never updated from official Splash's releases") {
            let folder = try SplashInstallTests.scratch()
            defer { try? FileManager.default.removeItem(at: folder) }
            let portApp = try fakeApp(in: folder, name: "Splash", identifier: SplashPort.appIdentifier, version: "1.8.2")
            let portRuntime = Splash.Runtime(root: portApp.appendingPathComponent(Splash.appRuntime), version: "1.8.2")
            try expect(SplashUpdate.install(of: portRuntime) == .port, "the port's app, by its identity")
            try expect(SplashUpdate.install(of: runtime("/somewhere/else", "1.8.2-m1.1")) == .port, "by its version")
            let officialApp = try fakeApp(in: folder, name: "Official", identifier: SplashUpdate.appIdentifier, version: "1.9.0")
            let official = Splash.Runtime(root: officialApp.appendingPathComponent(Splash.appRuntime), version: "1.9.0")
            if case .app = SplashUpdate.install(of: official) {} else { throw TestFailure(description: "the official app isn't updated as the app") }
            try expect(!SplashUpdate.Install.port.isOfficial && SplashUpdate.Install.nearloop.isOfficial, "only official builds are updated")
        },
        Test(name: "splash port: its update check says so without asking GitHub", timeout: 10) {
            let check = await SplashUpdate.check(runtime("/somewhere/else", "1.8.2-m1.1"))
            guard case .upToDate(let words) = check else { throw TestFailure(description: "the port was offered an update: \(check)") }
            try expect(words.contains("its own releases"), words)
        },
    ]
}
