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
        Test(name: "agent window: a long paste reaches an agent that redraws as it reads, whole and in order", timeout: 60) {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-pty-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            guard let helper = try buildHelper(in: work) else { return }
            let agent = try buildAgent(in: work)
            // Longer than the terminal's own buffers and the helper's queue together.
            var paste = Data(capacity: 300_000), sum: UInt64 = 0
            for index in 0..<300_000 {
                let byte = UInt8(33 + (index * 7 + index / 251) % 90)
                paste.append(byte)
                sum = sum &* 31 &+ UInt64(byte)
            }

            let run = Process()
            run.executableURL = helper
            run.arguments = ["--", agent.path, "\(paste.count)"]
            let output = Pipe(), input = Pipe()
            run.standardOutput = output
            run.standardInput = input
            let seen = TailBuffer()
            output.fileHandleForReading.readabilityHandler = { seen.add($0.availableData) }
            try run.run()
            defer {
                output.fileHandleForReading.readabilityHandler = nil
                if run.isRunning { run.terminate() }
            }
            try await waitFor("the agent to start", seconds: 10) { seen.text.contains("READY") }
            DispatchQueue.global().async { try? input.fileHandleForWriting.write(contentsOf: paste) }
            try await waitFor("the agent to read the paste", seconds: 20) { seen.text.contains("DONE") }
            try expect(seen.text.contains("DONE \(sum)"), "every byte, in order: \(seen.text.suffix(40))")
        },
        Test(name: "agent window: closing it ends an agent that is still writing", timeout: 60) {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-pty-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            guard let helper = try buildHelper(in: work) else { return }
            let agent = try buildAgent(in: work)
            let run = Process()
            run.executableURL = helper
            // It writes without end and pays no attention to the hangup, so only its terminal's closing stops it.
            run.arguments = ["--", agent.path, "forever"]
            let output = Pipe()
            run.standardOutput = output  // nobody reads it: the helper and the agent both wait to write
            run.standardInput = Pipe()
            try run.run()
            defer { if run.isRunning { kill(run.processIdentifier, SIGKILL) } }
            try await Task.sleep(for: .milliseconds(700))
            let children = ServerController.children(of: run.processIdentifier)
            try expectEqual(children.count, 1, "the agent runs")
            defer { for pid in children where kill(pid, 0) == 0 { kill(pid, SIGKILL) } }
            kill(run.processIdentifier, SIGHUP)
            try await waitFor("the helper to end", seconds: 5) { !run.isRunning }
            try expect(kill(children[0], 0) != 0, "and the agent with it")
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

    /// The end of what a program has written, collected as it comes.
    final class TailBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func add(_ more: Data) { lock.withLock { data = (data + more).suffix(4_096) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    /// Stands for a coding agent: a raw terminal, read 1 KB at a time, its screen redrawn after each read. It ends with
    /// a sum of what it read, or, given no number, writes until its terminal is gone.
    static func buildAgent(in work: URL) throws -> URL {
        let source = work.appendingPathComponent("agent.c"), agent = work.appendingPathComponent("agent")
        try """
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <termios.h>
        #include <unistd.h>
        static char in[1024], screen[16384];
        static int redraw(void) {
            for (size_t done = 0; done < sizeof screen;) {
                ssize_t count = write(1, screen + done, sizeof screen - done);
                if (count <= 0) return 0;
                done += (size_t)count;
            }
            return 1;
        }
        int main(int argc, char **argv) {
            struct termios raw;
            tcgetattr(0, &raw); cfmakeraw(&raw); tcsetattr(0, TCSANOW, &raw);
            memset(screen, ' ', sizeof screen);
            unsigned long want = strtoul(argv[argc - 1], NULL, 10), got = 0;
            unsigned long long sum = 0;
            if (want == 0) { signal(SIGHUP, SIG_IGN); while (redraw()) {} return 0; }
            if (write(1, "READY", 5) != 5) return 1;
            while (got < want) {
                ssize_t count = read(0, in, sizeof in);
                if (count <= 0) return 1;
                for (ssize_t i = 0; i < count; i++) sum = sum * 31 + (unsigned char)in[i];
                got += (unsigned long)count;
                if (!redraw()) return 1;
            }
            printf("DONE %llu\\r\\n", sum);
            return 0;
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        build.arguments = ["-O2", source.path, "-o", agent.path]
        try build.run(); build.waitUntilExit()
        try expectEqual(build.terminationStatus, 0, "the stand-in agent builds")
        return agent
    }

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
