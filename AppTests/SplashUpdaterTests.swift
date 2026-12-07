import Foundation

/// Keep Splash Up to Date: when a newer Splash installs by itself, and how Splash is found busy.
enum SplashUpdaterTests {
    static let all: [Test] = [
        Test(name: "splash updater: a newer Splash installs by itself only when allowed and idle") {
            let app = SplashUpdate.Install.app(URL(fileURLWithPath: "/Applications/Splash.app"))
            let brew = SplashUpdate.Install.homebrew(brew: "/opt/homebrew/bin/brew", formula: "splash")
            try expect(SplashUpdater.installsByItself(keep: true, release: "1.7.8", failed: nil, install: app, busy: nil), "idle app install")
            try expect(SplashUpdater.installsByItself(keep: true, release: "1.7.8", failed: "1.7.7", install: brew, busy: nil), "an older failure doesn't block")
            try expect(!SplashUpdater.installsByItself(keep: false, release: "1.7.8", failed: nil, install: app, busy: nil), "setting off")
            try expect(!SplashUpdater.installsByItself(keep: true, release: "1.7.8", failed: "1.7.8", install: app, busy: nil), "this release failed before")
            try expect(!SplashUpdater.installsByItself(keep: true, release: "1.7.8", failed: nil, install: .other, busy: nil), "unknown install")
            try expect(!SplashUpdater.installsByItself(keep: true, release: "1.7.8", failed: nil, install: app, busy: "a Splash model is loaded"), "busy")
            try expect(SplashUpdater.isFailure("Update failed: The download isn’t Splash"), "failure words")
            try expect(!SplashUpdater.isFailure("Updated to 1.7.8"), "success words")
        },
        Test(name: "splash updater: a process started from Splash's folder makes it busy") {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-splash-busy-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try expect(!SplashUpdater.processRunning(under: folder.path), "nothing runs from a new folder")
            let script = folder.appendingPathComponent("serve.sh")
            try "#!/bin/sh\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path]
            try process.run()
            defer { process.terminate() }
            try await Task.sleep(nanoseconds: 300_000_000)
            try expect(SplashUpdater.processRunning(under: folder.path), "a process started from the folder")
        },
    ]
}
