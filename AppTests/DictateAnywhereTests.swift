import Carbon
import Foundation

/// Dictation into any app: filler words come out of English only, Tidy Up's reply is pasted only when it is the
/// dictation cleaned, ⌘V is found on this Mac's keyboard layout, and the dictation shortcut can't be Quick Chat's.
enum DictateAnywhereTests {
    static let all: [Test] = [
        Test(name: "dictate anywhere: filler words come out with their commas, and a sentence keeps its capital") {
            let cases: [(String, String)] = [
                ("Um, fix the failing test in the parser.", "Fix the failing test in the parser."),
                ("I want, uh, to rename this function", "I want to rename this function"),
                ("Run the tests. Um, then commit.", "Run the tests. Then commit."),
                ("Make it uhm faster erm please", "Make it faster please"),
                ("That's it, um.", "That's it."),
                ("Hmm... let me think", "Let me think"),
                ("  um  ", ""),
            ]
            for (said, expected) in cases { try expectEqual(Fillers.removed(from: said, english: true), expected, said) }
        },
        Test(name: "dictate anywhere: words that only look like fillers stay") {
            let kept = ["Summarize the umbrella module", "Add a user number", "The error is in umask", "Rename er_code to error_code",
                        "Open src/um/main.rs", "Call uh.init() first"]
            for text in kept { try expectEqual(Fillers.removed(from: text, english: true), text, text) }
        },
        Test(name: "dictate anywhere: units after a number and acronyms in capitals stay; the same sounds elsewhere go") {
            let kept = ["Set the margin to 10 mm", "Take him to the ER now", "The film is 5 um thick", "HM Treasury published it",
                        "Make the gap 2.5 mm wider", "Use 12mm here"]
            for text in kept { try expectEqual(Fillers.removed(from: text, english: true), text, text) }
            try expectEqual(Fillers.removed(from: "Use 2 mm, um, no, 3 mm", english: true), "Use 2 mm, no, 3 mm", "the filler between goes")
            try expectEqual(Fillers.removed(from: "Mm, okay, ship it", english: true), "Okay, ship it", "a sound at the start goes")
        },
        Test(name: "dictate anywhere: in German, \"um\" is a word and stays") {
            let german = "Ich möchte um acht Uhr die Tests im Projekt laufen lassen und danach um neun die Änderungen prüfen."
            try expectEqual(Fillers.removed(from: german), german)
            try expect(Fillers.isEnglish("Um, please refactor the networking layer and add tests for the retry logic"), "English is English")
        },
        Test(name: "dictate anywhere: Tidy Up pastes the cleaned text, never an answer or an essay") {
            let said = "fix the bug in the login form where the pass word field isn't cleared"
            try expectEqual(TidyUp.cleaned("Fix the bug in the login form where the password field isn't cleared.", from: said),
                            "Fix the bug in the login form where the password field isn't cleared.")
            try expectEqual(TidyUp.cleaned("<think>ok</think>\n\"Fix the bug in the login form.\"", from: said), "Fix the bug in the login form.")
            let essay = String(repeating: "Here is how you could fix the login form. ", count: 5)
            try expectEqual(TidyUp.cleaned(essay, from: said), nil)
            try expectEqual(TidyUp.cleaned("   ", from: said), nil)
        },
        Test(name: "dictate anywhere: the shortcut is named as this Mac's keyboard prints it") {
            try expect(!Shortcut.dictation.display.isEmpty && Shortcut.dictation.display.hasPrefix("⌥"), "⌥ and a key")
        },
        Test(name: "dictate anywhere: a dead key is named by its own character") {
            // US International's apostrophe key waits for a letter to accent; macOS ships the layout, which is read here
            // without being turned on.
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.USInternational-PC"] as CFDictionary
            guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
                  let source = sources.first, let layout = KeyLayout.keyMap(of: source) else {
                print("    (skipped: no US International layout)"); return
            }
            try expectEqual(KeyLayout.printed(kVK_ANSI_Quote, layout: layout), "'")
            try expectEqual(KeyLayout.printed(kVK_ANSI_M, layout: layout), "m")
        },
        Test(name: "dictate anywhere: Press to Start and Stop unless Hold to Talk is chosen; letting go does nothing when idle") {
            defer { Prefs.defaults.removeObject(forKey: "dictationHold") }
            try expect(!Prefs.dictationHold, "press is the default")
            Prefs.dictationHold = true
            DictateAnywhere.shared.released()
            try expectEqual(DictateAnywhere.shared.stage, .idle)
        },
        Test(name: "dictate anywhere: the voice level is 0 in silence, rises with loudness, and eases rather than jumps") {
            try expectEqual(VoiceLevel.level(rms: 0), 0)
            try expect(VoiceLevel.level(rms: 0.01) > 0.2 && VoiceLevel.level(rms: 0.01) < 0.6, "speech is mid-scale")
            try expectEqual(VoiceLevel.level(rms: 1), 1)
            let smoother = Smoother()
            _ = smoother.step(to: 0, at: 100)
            let up = smoother.step(to: 1, at: 100.016)
            try expect(up > 0.2 && up < 1, "rises quickly but not at once: \(up)")
            var level = up
            for frame in 1...120 { level = smoother.step(to: 1, at: 100.016 + Double(frame) / 60) }
            try expect(level > 0.99, "reaches the voice")
            let down = smoother.step(to: 0, at: 100.016 + 121.0 / 60)
            try expect(down > 0.8, "falls gently: \(down)")
        },
        Test(name: "dictate anywhere: the dictation shortcut can't be Quick Chat's") {
            let keys = ["dictateAnywhereShortcut", "dictateAnywhereEnabled"]
            defer {
                keys.forEach { Prefs.defaults.removeObject(forKey: $0) }
                GlobalHotKey.dictation.unregister()
            }
            let dictation = GlobalHotKey.dictation
            try expect(dictation.standard != GlobalHotKey.quickChat.standard, "different defaults")
            dictation.set(GlobalHotKey.quickChat.shortcut)
            try expect(dictation.problem?.contains("Quick Chat") == true, "clash named: \(dictation.problem ?? "none")")
            dictation.set(dictation.standard)
            dictation.unregister()
        },
    ]

    /// Records what a live target was asked to do.
    final class Recorder: LiveTarget {
        var sends: [(erase: Int, text: String)] = []
        var screen = ""
        func send(erase: Int, text: String) -> Bool {
            sends.append((erase, text))
            screen = String(screen.dropLast(erase)) + text
            return true
        }
    }

    static let live: [Test] = [
        Test(name: "dictate anywhere: live text types only what changed, and corrects a revised word in place") {
            let screen = Recorder()
            let live = LiveText(screen)
            for heard in ["Fix", "Fix the", "Fix the bog", "Fix the bug in", "Fix the bug in parser", "Fix the bug in the parser."] {
                try expect(live.show(heard), "typed")
                try expectEqual(screen.screen, heard)
            }
            try expectEqual(screen.sends[2].erase, 0)
            try expectEqual(screen.sends[3].erase, 2, "\"og\" taken back")
            try expectEqual(screen.sends[3].text, "ug in")
            try expect(live.show("Fix the bug in the parser."), "nothing changed")
            try expectEqual(screen.sends.count, 6, "no send when nothing changed")
            try expect(live.show(""), "cancel")
            try expectEqual(screen.screen, "")
        },
        Test(name: "dictate anywhere: a dictation that continues the last one starts after a space, and takes it back on Esc") {
            let screen = Recorder()
            screen.screen = "Can you do that for a little bit?"
            let live = LiveText(screen, lead: " ")
            try expect(live.show("Hi, what can"), "typed")
            try expect(live.show("Hi, what can you do?"), "typed")
            try expectEqual(screen.screen, "Can you do that for a little bit? Hi, what can you do?")
            try expect(live.show(""), "cancelled")
            try expectEqual(screen.screen, "Can you do that for a little bit?", "the space goes too")
        },
        Test(name: "dictate anywhere: Return, Esc and Tab are never typed into an agent") {
            try expectEqual(LiveText.safe("run it\nnow\u{1B}[A\tok"), "run it now [A ok")
        },
        Test(name: "dictate anywhere: nearloop-pty runs a command unchanged and dictation types into it", timeout: 60) {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-pty-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            guard let helper = try buildHelper(in: work) else { return }

            let run = Process()
            run.executableURL = helper
            run.arguments = ["--label", "Test Agent · demo", "--", "/bin/sh", "-c", "read line; echo \"GOT:$line\"; exit 5"]
            let output = Pipe()
            run.standardOutput = output
            run.standardInput = Pipe()  // held open, like a terminal nobody types in
            try run.run()
            defer { if run.isRunning { run.terminate() } }
            var session: AgentPtySession?
            for _ in 0..<50 where session == nil {
                session = AgentSessions.all().first { $0.pid == run.processIdentifier }
                if session == nil { try await Task.sleep(nanoseconds: 100_000_000) }
            }
            guard let session else { throw TestFailure(description: "the session never appeared") }
            try expectEqual(session.label, "Test Agent · demo")
            try expect(FileManager.default.fileExists(atPath: session.socket.deletingPathExtension().appendingPathExtension("typed").path),
                       "the typed-time file is there")
            guard let writer = SessionWriter(session) else { throw TestFailure(description: "can't connect") }
            let live = LiveText(writer)
            try expect(live.show("hello wrold"), "typed")
            try expect(live.show("hello world"), "corrected")
            // Return, as the person would press it after checking the text (dictation itself never sends one).
            try expect(writer.send(erase: 0, text: "\n"), "return")
            for _ in 0..<50 where run.isRunning { try await Task.sleep(nanoseconds: 100_000_000) }
            try expectEqual(run.terminationStatus, 5, "the command's own exit status")
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            try expect(text.contains("GOT:hello world"), "the command got the corrected words: \(text.debugDescription)")
            try expect(!FileManager.default.fileExists(atPath: session.socket.path), "the socket is gone")
        },
        Test(name: "dictate anywhere: a session that stops reading makes a send give up rather than wait", timeout: 30) {
            // A listener that takes the connection and never reads, as a stuck agent's helper would.
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("nl-\(UUID().uuidString.prefix(6)).sock").path
            let listener = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(listener); unlink(path) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: Array(path.utf8))
                raw[path.utf8.count] = 0
            }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            try expect(bound == 0 && listen(listener, 1) == 0, "listening")
            let session = AgentPtySession(pid: 0, label: "Stuck", socket: URL(fileURLWithPath: path), lastActive: Date())
            guard let writer = SessionWriter(session) else { throw TestFailure(description: "can't connect") }
            let start = Date()
            var sent = true
            for _ in 0..<64 where sent { sent = writer.send(erase: 0, text: String(repeating: "word ", count: 400)) }
            try expect(!sent, "a send gave up once the session's buffer was full")
            try expect(Date().timeIntervalSince(start) < 5, "within moments: \(Date().timeIntervalSince(start)) s")
        },
        Test(name: "dictate anywhere: leaving an agent's window doesn't make it the latest; coming in and typing do", timeout: 60) {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-pty-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            guard let helper = try buildHelper(in: work) else { return }
            let run = Process()
            run.executableURL = helper
            run.arguments = ["--", "/bin/sleep", "30"]
            let output = Pipe(), input = Pipe()
            run.standardOutput = output
            run.standardInput = input
            output.fileHandleForReading.readabilityHandler = { _ = $0.availableData }  // the echo is read, so nothing waits on it
            try run.run()
            defer {
                output.fileHandleForReading.readabilityHandler = nil
                if run.isRunning { run.terminate() }
            }
            var session: AgentPtySession?
            for _ in 0..<50 where session == nil {
                session = AgentSessions.all().first { $0.pid == run.processIdentifier }
                if session == nil { try await Task.sleep(nanoseconds: 100_000_000) }
            }
            guard let session else { throw TestFailure(description: "the session never appeared") }
            let info = session.socket.deletingPathExtension().appendingPathExtension("json")
            let typed = session.socket.deletingPathExtension().appendingPathExtension("typed")
            func modified(_ url: URL) throws -> Date {
                try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date ?? .distantPast
            }
            func send(_ text: String) async throws {
                try await Task.sleep(nanoseconds: 200_000_000)
                input.fileHandleForWriting.write(Data(text.utf8))
                try await Task.sleep(nanoseconds: 400_000_000)
            }
            let (active, keyed) = (try modified(info), try modified(typed))
            try await send("\u{1B}[O")
            try expectEqual(try modified(info), active, "leaving the window isn't being in it")
            try await send("\u{1B}[I")
            try expect(try modified(info) > active, "coming into the window is")
            try expectEqual(try modified(typed), keyed, "but isn't typing")
            try await send("x")
            try expect(try modified(typed) > keyed, "a key is typing")
        },
    ]

    /// Builds nearloop-pty from its source into `work`; nil, and the test skipped, without clang or the source.
    static func buildHelper(in work: URL) throws -> URL? {
        let clang = URL(fileURLWithPath: "/usr/bin/clang")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AgentPty/nearloop-pty.c")
        guard FileManager.default.isExecutableFile(atPath: clang.path), FileManager.default.fileExists(atPath: source.path) else {
            print("    (skipped: no clang or no AgentPty source)"); return nil
        }
        let helper = work.appendingPathComponent("nearloop-pty")
        let build = Process()
        build.executableURL = clang
        build.arguments = ["-O2", "-Wall", "-Werror", "-mmacosx-version-min=14.0", source.path, "-o", helper.path]
        try build.run(); build.waitUntilExit()
        try expectEqual(build.terminationStatus, 0, "helper builds without warnings")
        return helper
    }
}
