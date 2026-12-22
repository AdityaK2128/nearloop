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
        Test(name: "splash port: found where its installer puts it, by the version its current link names") {
            let folder = try SplashInstallTests.scratch()
            defer { try? FileManager.default.removeItem(at: folder) }
            let fm = FileManager.default
            // As install-m1.sh leaves a Mac that had an older version: both folders, the link, and the command.
            let home = folder.appendingPathComponent("Application Support/Splash-M1"), bin = folder.appendingPathComponent("bin")
            for part in [home, bin] { try fm.createDirectory(at: part, withIntermediateDirectories: true) }
            for version in ["1.8.2-m1.1", "1.9.1-m1"] { _ = try SplashInstallTests.fakeEngine(in: home, name: version, version: version) }
            try fm.createSymbolicLink(atPath: home.appendingPathComponent("current").path, withDestinationPath: "1.9.1-m1")
            let command = bin.appendingPathComponent(SplashPort.command)
            try Data("""
            #!/bin/sh
            export PYTHONDONTWRITEBYTECODE=1
            exec "\(home.path)/current/python/bin/python3" -u "\(home.path)/current/install/launcher.py" "$@"
            """.utf8).write(to: command)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
            let mine = folder.resolvingSymlinksInPath().path
            let found = SplashPort.runtimeFolders(commandFolders: [bin.path]).filter { $0.path.hasPrefix(mine) }.compactMap(Splash.runtime(at:))
            try expectEqual(found.map(\.version), ["1.9.1-m1"], "the version in use")
            try expect(found.allSatisfy { SplashUpdate.install(of: $0) == .port }, "known as the port")
            try expect(Updater.isNewer("1.9.1-m1", than: "1.8.2-m1.1") && Updater.isNewer("1.9.1-m1.1", than: "1.9.1-m1"), "newer versions first")
        },
        Test(name: "splash port: one installed while Nearloop is open is used everywhere once looked for", timeout: 120) {
            let folder = try SplashInstallTests.scratch(), picked = Prefs.splashFolder
            defer { try? FileManager.default.removeItem(at: folder); Prefs.splashFolder = picked }
            // A picked folder comes first, whatever Splash this Mac has.
            let before = try engineThatChecks(in: folder, name: "before", version: "1.9.1", runsHere: true)
            let after = try engineThatChecks(in: folder, name: "after", version: "1.9.1-m1", runsHere: true)
            let installer = await SplashEngineInstaller.shared, updater = await SplashUpdater.shared
            Prefs.splashFolder = before.root.path
            await installer.rescan()
            try expectEqual(Splash.runtime?.version, "1.9.1", "the first one")
            let changes = await installer.changes
            Prefs.splashFolder = after.root.path
            await installer.refresh(found: Splash.findRuntime())
            try expectEqual(Splash.runtime?.version, "1.9.1-m1", "downloads and loads")
            try expectEqual(await updater.runtime?.version, "1.9.1-m1", "Settings")
            try expectEqual(await installer.changes, changes + 1, "Discover and Home are told")
            try expect(await !installer.rescanning, "and the look is over")
            await installer.refresh(found: Splash.findRuntime())
            try expectEqual(await installer.changes, changes + 1, "nothing is looked for when nothing changed")
            Prefs.splashFolder = before.root.path
            await installer.rescan()
            try expectEqual(await updater.runtime?.version, "1.9.1", "Check Again")
            try expectEqual(Splash.runtime?.version, "1.9.1", "Check Again, for downloads and loads")
        },
        Test(name: "splash port: a look for Splash is remembered without a Library scan") {
            let folder = try SplashInstallTests.scratch(), picked = Prefs.splashFolder
            defer { try? FileManager.default.removeItem(at: folder); Prefs.splashFolder = picked }
            let port = try engineThatChecks(in: folder, name: "port", version: "1.9.1-m1", runsHere: true)
            Prefs.splashFolder = port.root.path
            _ = Splash.findRuntime()
            try expectEqual(Splash.runtime?.version, "1.9.1-m1", "what a download then uses")
        },
        Test(name: "splash port: GitHub failing once doesn't hide it, and it's asked again", timeout: 60) {
            let answers = Answers()
            let installer = await SplashEngineInstaller(questions: .init(
                latest: { SplashPortTests.release }, system: { _ in nil }, gpuFamily: { _ in answers.next(\.official) },
                gpu: { .init(family: 7, name: "Apple M1") },
                port: { SplashPort.fit(required: answers.next(\.port), gpu: .init(family: 7, name: "Apple M1")) }))
            await installer.prepare()
            try expect(await installer.unmet == nil && !installer.gpuTooOld, "nothing is said about a rule that wasn't read")
            await installer.prepare()
            try expect(await installer.unmet?.contains("Apple M1 is family 7") == true && installer.gpuTooOld, "asked again, it's read")
            await installer.askPort()
            try expect(await installer.port == .unread && installer.port.advice?.contains("may run") == true, "the build is still named")
            await installer.askPort()
            try expect(await installer.port == .runs && installer.port.advice?.contains("runs on this Mac") == true, "asked again, it runs")
            let asked = answers.asked
            await installer.prepare()
            await installer.askPort()
            try expectEqual(answers.asked, asked, "what is known isn't asked for again")
        },
        Test(name: "splash port: a page that closes while GitHub is asked doesn't turn the answer into a failure", timeout: 30) {
            let installer = await SplashEngineInstaller(questions: .init(
                latest: { try await Task.sleep(for: .milliseconds(200)); return SplashPortTests.release }, system: { _ in nil },
                gpuFamily: { _ in 9 }, gpu: { .init(family: 7, name: "Apple M1") },
                port: { (try? await Task.sleep(for: .milliseconds(200))) == nil ? .unread : .runs }))
            let page = Task { async let release: Void = installer.prepare(); async let port: Void = installer.askPort(); _ = await (release, port) }
            try await Task.sleep(for: .milliseconds(50))
            page.cancel()
            // The page opened next waits for the same answers.
            await installer.prepare()
            await installer.askPort()
            try expect(await installer.gpuTooOld && installer.problem == nil, "Splash's release was read")
            try expect(await installer.port == .runs, "and whether the M1/M2 build runs")
        },
        Test(name: "splash port: Install reads a rule it couldn't before, and downloads nothing this Mac can't run", timeout: 120) {
            let answers = Answers()
            let installer = await SplashEngineInstaller(questions: .init(
                latest: { SplashPortTests.release }, system: { _ in nil }, gpuFamily: { _ in answers.next(\.official) },
                gpu: { .init(family: 8, name: "Apple M2") }, port: { .runs }))
            await installer.prepare()
            await installer.install()
            while await installer.working { try await Task.sleep(for: .milliseconds(50)) }
            try expect(await installer.unmet?.contains("Apple M2 is family 8") == true, "why it can't run")
            try expectEqual(await installer.problem, nil, "nothing was tried")
        },
        Test(name: "splash port: offered for a GPU that's too old, not for macOS and not in place of itself") {
            let gpu = "Splash needs Apple GPU family 9 or newer (M3 or later) on macOS 26.4 or newer; this Mac has Apple M1 (Apple GPU family 7) on macOS 26.4.0 (apple_gpu_family_9_required)"
            try expect(SplashPort.mayHelp(gpu, of: runtime("/somewhere/else", "1.9.1")), "official Splash")
            try expect(!SplashPort.mayHelp(gpu, of: runtime("/somewhere/else", "1.9.1-m1")), "the port itself")
            try expect(!SplashPort.mayHelp("Splash needs … (macos_26_4_required)", of: runtime("/somewhere/else", "1.9.1")), "macOS")
            try expect(!SplashPort.mayHelp(nil), "nothing wrong")
            try expect(SplashPort.fit(required: 7, gpu: .init(family: 7, name: "Apple M1")) == .runs, "an M1")
            try expect(SplashPort.fit(required: 8, gpu: .init(family: 7, name: "Apple M1")) == .refuses, "a build that needs more")
            try expect(SplashPort.fit(required: nil, gpu: .init(family: 7, name: "Apple M1")) == .unread, "a rule that wasn't read")
            try expect(SplashPort.Fit.refuses.advice == nil, "a build that can't run isn't advised")
        },
    ]

    /// A Splash release whose download goes nowhere.
    static var release: SplashUpdate.Release {
        let nowhere = URL(fileURLWithPath: "/nowhere/Splash.dmg")
        return SplashUpdate.Release(version: "1.9.1", published: nil, notes: [], page: nowhere, dmg: nowhere, sums: nil,
                                    image: .init(name: "Splash.dmg", url: nowhere, size: 1))
    }

    /// GitHub's answers about the GPU each Splash needs: the first request fails.
    final class Answers: @unchecked Sendable {
        var official: [Int?] = [nil, 9], port: [Int?] = [nil, 7]
        private(set) var asked = 0
        func next(_ which: ReferenceWritableKeyPath<Answers, [Int?]>) -> Int? {
            asked += 1
            return self[keyPath: which].isEmpty ? nil : self[keyPath: which].removeFirst()
        }
    }
}
