import Foundation

/// Updating Splash: reading GitHub's release, its notes and checksums, and telling how Splash was installed.
enum SplashUpdateTests {
    static func release(tag: String, body: String, assets: [String]) -> Data {
        let list: [[String: Any]] = assets.map { ["name": $0, "browser_download_url": "https://github.com/incoai/splash/releases/download/\(tag)/\($0)"] }
        return try! JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "html_url": "https://github.com/incoai/splash/releases/tag/\(tag)",
            "published_at": "2026-12-05T10:00:00Z", "body": body, "assets": list,
        ] as [String: Any])
    }

    static let all: [Test] = [
        Test(name: "splash update: a release gives its version, disk image, checksums and notes") {
            let data = release(tag: "v2.0.1", body: "## What's new\n\n- **Faster** decoding on long prompts. More words here.\n* Fixes a crash in [the server](https://example.com/x) when idle\nplain line\n- `serve` takes --port",
                               assets: ["appcast.xml", "SHA256SUMS", "splash-2.0.1-arm64-macos26.tar.gz", "Splash.dmg", "Splash-2.0.1.dmg"])
            let found = try SplashUpdate.parse(data)
            try expectEqual(found.version, "2.0.1")
            try expectEqual(found.dmg?.lastPathComponent, "Splash-2.0.1.dmg", "the versioned image is preferred")
            try expectEqual(found.sums?.lastPathComponent, "SHA256SUMS")
            try expectEqual(found.notes, ["Faster decoding on long prompts.", "Fixes a crash in the server when idle", "serve takes --port"])
            try expect(found.published != nil, "the date is read")
            // Without a versioned image, any disk image will do; without one at all, there is nothing to install.
            try expectEqual(try SplashUpdate.parse(release(tag: "3.0", body: "", assets: ["Splash.dmg"])).dmg?.lastPathComponent, "Splash.dmg")
            try expect(try SplashUpdate.parse(release(tag: "3.0", body: "", assets: ["a.tar.gz"])).dmg == nil, "no image")
            try expect((try? SplashUpdate.parse(Data("{}".utf8))) == nil, "not a release")
        },
        Test(name: "splash update: notes stop at the limit") {
            let body = (1...10).map { "- point \($0)" }.joined(separator: "\n")
            try expectEqual(SplashUpdate.notes(body).count, 6)
            try expectEqual(SplashUpdate.notes(body, limit: 2), ["point 1", "point 2"])
        },
        Test(name: "splash update: a checksum is found by file name, in either mode") {
            let a = String(repeating: "a", count: 64), b = String(repeating: "B", count: 64)
            let sums = "\(a)  Splash.dmg\n\(b) *Splash-2.0.1.dmg\nshort  other.dmg\n"
            try expectEqual(SplashUpdate.checksum(in: sums, for: "Splash-2.0.1.dmg"), b.lowercased())
            try expectEqual(SplashUpdate.checksum(in: sums, for: "Splash.dmg"), a)
            try expect(SplashUpdate.checksum(in: sums, for: "other.dmg") == nil, "a malformed line isn't a checksum")
            try expect(SplashUpdate.checksum(in: sums, for: "missing.dmg") == nil, "a file not listed")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-sha-\(UUID().uuidString)")
            try Data("abc".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            try expectEqual(try SplashUpdate.sha256(of: file), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        },
        Test(name: "splash update: the install is told from where the runtime lives") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-splash-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let inApp = root.appendingPathComponent("Applications/Splash.app/Contents/Resources/splash")
            try FileManager.default.createDirectory(at: inApp, withIntermediateDirectories: true)
            try expectEqual(SplashUpdate.install(of: Splash.Runtime(root: inApp, version: "1.0")),
                            .app(root.appendingPathComponent("Applications/Splash.app").resolvingSymlinksInPath()))
            let cellar = root.appendingPathComponent("brew/Cellar/splash/1.5.0")
            try FileManager.default.createDirectory(at: cellar.appendingPathComponent("libexec"), withIntermediateDirectories: true)
            let brew = root.resolvingSymlinksInPath().path + "/brew/bin/brew"
            try expectEqual(SplashUpdate.install(of: Splash.Runtime(root: cellar.appendingPathComponent("libexec"), version: "1.5.0")),
                            .homebrew(brew: brew, formula: "incoai/tap/splash"))
            try Data(#"{"source":{"tap":"homebrew/core"}}"#.utf8).write(to: cellar.appendingPathComponent("INSTALL_RECEIPT.json"))
            try expectEqual(SplashUpdate.install(of: Splash.Runtime(root: cellar.appendingPathComponent("libexec"), version: "1.5.0")),
                            .homebrew(brew: brew, formula: "splash"))
            try expectEqual(SplashUpdate.install(of: Splash.Runtime(root: root, version: "1.0")), .other)
        },
        Test(name: "splash update: the Splash app stays found while Launch Services loses it after an update, never from the Bin") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-apps-\(UUID().uuidString.prefix(8))")
            defer {
                try? FileManager.default.removeItem(at: root)
                Prefs.defaults.removeObject(forKey: "splashAppPath")
            }
            func app(_ path: String, id: String = "ai.inco.splash") throws -> URL {
                let app = root.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
                try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
                    .write(to: app.appendingPathComponent("Contents/Info.plist"))
                return app
            }
            let splash = try app("Applications/Splash.app"), binned = try app(".Trash/Splash.app"), other = try app("Applications/Other.app", id: "com.example.other")
            let otherDisk = try app("Volumes/Disk/.Trashes/501/Splash.app"), mounted = try app("Volumes/Splash/Splash.app")
            try expectEqual(Splash.apps(listed: [splash, other]).map(\.path), [splash.path], "only Splash")
            try expectEqual(Prefs.splashAppPath, splash.standardizedFileURL.path, "remembered")
            try expectEqual(Splash.apps(listed: []).map(\.path), [splash.standardizedFileURL.path], "Launch Services lost it: still found")
            try expectEqual(Splash.apps(listed: [binned, otherDisk], remembered: nil), [], "an old copy in a Bin isn't Splash in use")
            try expectEqual(Splash.apps(listed: [mounted]).map(\.path), [mounted.path, splash.standardizedFileURL.path], "another copy listed while it's lost")
            try expectEqual(Prefs.splashAppPath, splash.standardizedFileURL.path, "and the one remembered stays so")
            try FileManager.default.removeItem(at: splash)
            try expectEqual(Splash.apps(listed: [mounted]).map(\.path), [mounted.path], "once it's gone, the one listed")
            try expectEqual(Prefs.splashAppPath, mounted.standardizedFileURL.path, "is remembered instead")
            try FileManager.default.removeItem(at: mounted)
            try expectEqual(Splash.apps(listed: []), [], "an app since deleted isn't found")
        },
        Test(name: "splash update: an app that isn't Splash, or isn't newer, is refused before its signature is read") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-splash-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            func app(_ id: String, _ version: String) throws -> URL {
                let url = root.appendingPathComponent("\(UUID().uuidString).app")
                try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
                try (["CFBundleIdentifier": id, "CFBundleShortVersionString": version] as NSDictionary).write(to: url.appendingPathComponent("Contents/Info.plist"))
                return url
            }
            func refusal(_ url: URL) -> String { do { try SplashUpdate.verify(url, team: "TEAM", newerThan: "1.7.6"); return "" } catch { return error.localizedDescription } }
            try expect(refusal(try app("com.example.other", "9.0")).contains("isn’t Splash"), "another app")
            try expect(refusal(try app(SplashUpdate.appIdentifier, "1.7.6")).contains("isn’t newer"), "the same version")
            try expect(refusal(try app(SplashUpdate.appIdentifier, "1.8.0")).contains("signed"), "unsigned")
            try expectEqual(SplashUpdate.version(of: try app(SplashUpdate.appIdentifier, "1.8.0")), "1.8.0")
        },
    ]
}
