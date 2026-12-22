import AppKit
import JavaScriptCore
import SwiftUI

/// What the review before 3.14 found, each as it went wrong: the fans' quick Auto and Manual, a scan asked for during
/// a scan, a drafter two models want, dictation's closed chooser, undo in Chat, the phone page's lists, linked
/// instruction files, DuckDuckGo's page about anomalies, and a Splash that doesn't answer once.
@MainActor
enum ReviewTests {
    static func folder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Stands for the fan helper: takes speeds and answers Auto only when told to. It writes nothing.
    final class StandInFans: NSObject, NSXPCListenerDelegate, FanControlProtocol {
        let listener = NSXPCListener.anonymous()
        private let lock = NSLock()
        private var speeds = 0, ended = 0
        private var waiting: [(String?) -> Void] = []
        var manualCount: Int { lock.withLock { speeds } }
        var endedCount: Int { lock.withLock { ended } }
        var waitingCount: Int { lock.withLock { waiting.count } }

        override init() {
            super.init()
            listener.delegate = self
            listener.resume()
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: FanControlProtocol.self)
            connection.exportedObject = self
            connection.invalidationHandler = { [weak self] in self.map { fans in fans.lock.withLock { fans.ended += 1 } } }
            connection.resume()
            return true
        }

        func version(reply: @escaping (Int) -> Void) { reply(FanControlService.version) }
        func setManual(share: Double, reply: @escaping (String?) -> Void) { lock.withLock { speeds += 1 }; reply(nil) }
        func setAutomatic(reply: @escaping (String?) -> Void) { lock.withLock { waiting.append(reply) } }
        func answer() { lock.withLock { defer { waiting = [] }; return waiting }.forEach { $0(nil) } }
    }

    /// The phone page's own text functions, run as the phone runs them.
    static func page(_ markdown: String) throws -> String {
        let script = RemoteWeb.script
        guard let start = script.range(of: "function esc("), let end = script.range(of: "function seconds("),
              let context = JSContext() else { throw TestFailure(description: "the page's text functions weren't found") }
        context.evaluateScript("const S = { conv: null }; const icon = () => ''; const host = u => u;\n" + script[start.lowerBound..<end.lowerBound])
        let html = context.objectForKeyedSubscript("md")?.call(withArguments: [markdown])?.toString()
        if let problem = context.exception { throw TestFailure(description: "the page's script failed: \(problem)") }
        return html ?? ""
    }

    static let all: [Test] = [
        Test(name: "fans: Auto then Manual again, before the helper answers, keeps the fans on Manual", timeout: 30) {
            defer { ["fansManual", "fansShare"].forEach { Prefs.defaults.removeObject(forKey: $0) } }
            let helper = StandInFans()
            let fans = FanControl(testHelper: { NSXPCConnection(listenerEndpoint: helper.listener.endpoint) })
            fans.setManual(true)
            try await waitFor("the first speed", seconds: 5) { helper.manualCount == 1 }
            fans.setManual(false)
            try await waitFor("Auto to reach the helper", seconds: 5) { helper.waitingCount == 1 }
            fans.setManual(true)
            try await waitFor("the second speed", seconds: 5) { helper.manualCount == 2 }
            helper.answer()
            try await Task.sleep(for: .milliseconds(400))
            try expectEqual(helper.endedCount, 0, "the connection that holds the fans stays")
            fans.setManual(false)
            try await waitFor("Auto again", seconds: 5) { helper.waitingCount == 1 }
            helper.answer()
            try await waitFor("the helper to be let go", seconds: 5) { helper.endedCount == 1 }
        },
        Test(name: "library: a model added while a scan runs is found by the scan asked for then", timeout: 120) {
            let library = try folder("library"), store = AppStore.shared
            defer { try? FileManager.default.removeItem(at: library) }
            let before = store.libraries
            store.setLibraries(before + [library.path])
            defer { store.setLibraries(before) }
            // The folders are listed first; the agents and benchmarks read after that take longer.
            var listed = 0
            let watch = store.$models.dropFirst().sink { _ in listed += 1 }
            defer { watch.cancel() }
            let first = Task { await store.scan() }
            try await waitFor("the first scan to have listed the folders", seconds: 60) { listed > 0 }
            let model = library.appendingPathComponent("added-model")
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            try Data(#"{"model_type": "qwen3_5"}"#.utf8).write(to: model.appendingPathComponent("config.json"))
            await store.scan()
            try expect(store.models.contains { $0.path.hasSuffix("/added-model") }, "the added model is listed")
            await first.value
        },
        Test(name: "downloads: two models that want the same drafter each get it", timeout: 60) {
            let root = try folder("drafter")
            defer { try? FileManager.default.removeItem(at: root) }
            let downloads = Downloads.shared
            defer { UserDefaults.standard.removeObject(forKey: "downloadDrafters") }
            @MainActor func job(_ id: String, _ state: Downloads.State) throws -> URL {
                let place = root.appendingPathComponent(id.replacingOccurrences(of: "/", with: "--"))
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                var job = Downloads.Job(id: id, title: id, expected: 1, folder: place)
                job.state = state
                downloads.put(job)
                return place
            }
            let drafter = try job("test/drafter", .finished)
            try Data("weights".utf8).write(to: drafter.appendingPathComponent("model.safetensors"))
            let one = try job("test/one", .finished)
            _ = try job("test/two", .running)
            downloads.attach(drafter: "test/drafter", to: "test/one")
            downloads.attach(drafter: "test/drafter", to: "test/two")
            try expectEqual(downloads.attachedModels(of: "test/drafter").sorted(), ["test/one", "test/two"], "both ask for it")
            downloads.placeDrafters()
            let weights = "dflash2/model.safetensors"
            try expect(FileManager.default.fileExists(atPath: one.appendingPathComponent(weights).path), "moved into the first")
            let two = try job("test/two", .finished)
            downloads.placeDrafters()
            try await waitFor("the second's copy", seconds: 20) { downloads.attachedDrafter(of: "test/two") == nil }
            try expect(FileManager.default.fileExists(atPath: two.appendingPathComponent(weights).path), "copied into the second")
            try expect(FileManager.default.fileExists(atPath: one.appendingPathComponent(weights).path), "and still in the first")
            try expect(!FileManager.default.fileExists(atPath: two.appendingPathComponent(".dflash2-copying").path), "nothing left over")
        },
        Test(name: "dictation: a model that arrives after its chooser was closed doesn't turn the microphone on") {
            let dictation = Dictation.shared
            defer { Dictation.choice = nil; Dictation.choicePath = nil }
            var text = ""
            dictation.chooseModel("test", text: Binding(get: { text }, set: { text = $0 }))
            try expectEqual(dictation.choosing, "test", "the chooser is open")
            dictation.choosing = nil
            dictation.choose("test-model", at: NSTemporaryDirectory())
            try expectEqual(dictation.listening, nil, "nothing listens")
            try expectEqual(Dictation.choice, "test-model", "but it's the one dictation uses from now on")
        },
        Test(name: "chat: undo brings a sent message back, and works on what is typed after it") {
            var text = ""
            let editor = ComposerEditor(text: Binding(get: { text }, set: { text = $0 }), focus: 0, onSend: {}, onImages: { _ in })
            let coordinator = editor.makeCoordinator()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let view = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
            view.isRichText = false
            view.allowsUndo = true
            coordinator.attach(to: view)
            view.font = .systemFont(ofSize: 17)
            window.contentView?.addSubview(view)
            // A pass of the run loop ends an undo step, as each key press does in the app.
            @MainActor func type(_ words: String) async throws {
                view.insertText(words, replacementRange: view.selectedRange())
                try await Task.sleep(for: .milliseconds(30))
            }
            @MainActor func send() async throws {
                text = ""
                coordinator.show("", in: view)
                try await Task.sleep(for: .milliseconds(30))
            }
            try await type("A first message, rather long")
            try expectEqual(text, "A first message, rather long", "typing reaches the draft")
            try await send()
            try expectEqual(view.string, "", "sent")
            try await type("Two")
            try expectEqual(view.font?.pointSize, 17, "the font stays")
            view.undoManager?.undo()
            try expectEqual(view.string, "", "undo takes back what was typed after")
            view.undoManager?.undo()
            try expectEqual(view.string, "A first message, rather long", "then the message sent comes back")
            try expectEqual(text, view.string, "in the draft too")
            coordinator.show("dictated words", in: view)
            try expectEqual(view.undoManager?.canUndo, false, "text put in by the app starts undo over")
            view.undoManager?.undo()
            try expectEqual(view.string, "dictated words", "and undo leaves it alone")
        },
        Test(name: "phone page: numbered steps keep their numbers around code, and lists don't mix") {
            let steps = try page("1. First\n\n```sh\nls\n```\n\n2. Second\n\n```sh\npwd\n```\n\n3. Third")
            try expect(steps.contains("<ol><li>First") && steps.contains(#"<ol start="2"><li>Second"#) && steps.contains(#"<ol start="3"><li>Third"#), steps)
            let inside = try page("1. First\n   ```sh\n   ls\n     -l\n   ```\n2. Second")
            try expectEqual(inside.components(separatedBy: "<ol").count, 2, "one list: \(inside)")
            try expect(inside.contains("ls\n  -l</code>") && inside.contains("</li><li>Second"), "the code in its step, its indent taken off: \(inside)")
            let mixed = try page("- a\n- b\n1. c")
            try expectEqual(mixed, "<ul><li>a</li><li>b</li></ul><ol><li>c</li></ol>", "bullets, then numbers")
            try expectEqual(try page("- a\n  - b\n- c"), "<ul><li>a<ul><li>b</li></ul></li><li>c</li></ul>", "nested")
            try expectEqual(try page("1. a\n   more\n\nAfter"), "<ol><li>a more</li></ol><p>After</p>", "a line that goes on, then a paragraph")
            try expectEqual(try page("1. a\n\n   Its own paragraph\n2. b"), "<ol><li>a<p>Its own paragraph</p></li><li>b</li></ol>", "a step's own paragraph")
            try expect(try page("1. <b>\n   ```\n   <i>").contains("&lt;i&gt;"), "nothing in a step reaches the page as HTML")
        },
        Test(name: "images: the line goes into the file a linked CLAUDE.md leads to, and the link stays") {
            let root = try folder("links"), fm = FileManager.default
            defer { try? fm.removeItem(at: root); Prefs.imageToolCreated = [] }
            let home = root.appendingPathComponent("agent"), kept = root.appendingPathComponent("dotfiles")
            for place in [home, kept] { try fm.createDirectory(at: place, withIntermediateDirectories: true) }
            let real = kept.appendingPathComponent("shared.md"), link = home.appendingPathComponent("CLAUDE.md")
            try Data("Mine\n".utf8).write(to: real)
            try fm.createSymbolicLink(atPath: kept.appendingPathComponent("second.md").path, withDestinationPath: "shared.md")
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../dotfiles/second.md")
            let file = ImageSidecar.InstructionFile(agent: "Test", url: link, home: home)
            func isLink() -> Bool { (try? fm.destinationOfSymbolicLink(atPath: link.path)) == "../dotfiles/second.md" }
            try ImageSidecar.setInstruction(true, for: file)
            try expect(isLink(), "still a link")
            try expect(ImageSidecar.hasInstruction(real) && ImageSidecar.hasInstruction(link), "the line is in the file it leads to")
            try ImageSidecar.setInstruction(false, for: file)
            try expect(isLink(), "still a link")
            try expectEqual(try String(contentsOf: real, encoding: .utf8), "Mine\n", "as it was")
            // A link to a file that isn't there yet.
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../dotfiles/new/later.md")
            try ImageSidecar.setInstruction(true, for: file)
            try expect(ImageSidecar.hasInstruction(kept.appendingPathComponent("new/later.md")), "made where the link leads")
            try expect((try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil, "still a link")
        },
        Test(name: "web search: results about anomalies are results; the page asking for a person isn't") {
            let results = #"<div class="result"><a rel="nofollow" class="result__a" href="https://example.com/a">Anomaly detection</a><a class="result__snippet" href="https://example.com/a">An anomaly is…</a></div>"#
            try expectEqual(try WebSearch.readDuckDuckGo(results).map(\.title), ["Anomaly detection"], "read as results")
            do {
                _ = try WebSearch.readDuckDuckGo(#"<div class="anomaly-modal__title">Unfortunately, bots use DuckDuckGo too.</div>"#)
                throw TestFailure(description: "the check for a person was read as an empty page of results")
            } catch let failure as WebSearch.Failure { try expectEqual(failure.code, "rate_limited", "what it says") }
            try expectEqual(try WebSearch.readDuckDuckGo("<div>No results.</div>").count, 0, "a search with no results")
        },
        Test(name: "splash: a check that gets no answer once is asked again, and its answer kept", timeout: 30) {
            let folder = try SplashInstallTests.scratch()
            defer { try? FileManager.default.removeItem(at: folder); Splash.askAgain() }
            let runtime = try SplashPortTests.engineThatChecks(in: folder, name: "busy", version: "1.9.0", runsHere: true)
            guard let engine = runtime.engine else { throw TestFailure(description: "no engine") }
            func write(_ script: Data) throws {
                try script.write(to: engine)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
            }
            // An engine that can't be started stands for one that gave no answer in time.
            let works = try Data(contentsOf: engine)
            try write(Data("#!/no/such/shell\n".utf8))
            try expect(Splash.families(of: runtime).isEmpty && Splash.silent(runtime), "nothing is known about it")
            try expect(Splash.deviceProblem(of: runtime) == nil, "and it isn't called one that can't run")
            try write(works)
            try expect(Splash.families(of: runtime).isEmpty, "not asked again right away")
            Splash.askAgain()
            try expect(!Splash.families(of: runtime).isEmpty && !Splash.silent(runtime), "asked again, it runs")
        },
        Test(name: "splash downloads: progress lines come whole, however their pieces arrive") {
            let lines = OutputLines(), text = "{\"a\": \"é\"}\nnext\nrest"
            var seen: [String] = []
            for byte in Data(text.utf8) { seen += lines.add(Data([byte])) }
            try expectEqual(seen, ["{\"a\": \"é\"}", "next"], "one byte at a time, a letter of two bytes included")
            try expectEqual(lines.add(Data(" of it\n\n".utf8)), ["rest of it", ""], "the rest once it ends")
        },
    ]
}
