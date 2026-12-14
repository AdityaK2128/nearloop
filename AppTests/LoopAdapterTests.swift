import Foundation

/// Loop adapters: which Splash families run one, and reading an adapter's folder.
enum LoopAdapterTests {
    static let all: [Test] = [
        Test(name: "loop adapter: a family loops only when Splash takes the option and doesn't list it as unusable") {
            let looping: [String: Any] = ["context_tokens": 262144, "unusable": ["--ple-memory"]]
            let plain: [String: Any] = ["context_tokens": 262144, "unusable": ["--loop-adapter"]]
            let old: [String: Any] = ["context_tokens": 262144]
            try expect(Splash.Family.reported(looping, takesLoops: true)?.loops == true, "looping family")
            try expect(Splash.Family.reported(looping, takesLoops: false)?.loops == false, "a Splash without the option")
            try expect(Splash.Family.reported(plain, takesLoops: true)?.loops == false, "listed as unusable")
            try expect(Splash.Family.reported(old, takesLoops: true)?.loops == false, "a report that doesn't say")
            try expect(Splash.Family.reported(["context_tokens": 0], takesLoops: true) == nil, "no context window")
        },
        Test(name: "loop adapter: a folder is an adapter only with its manifest, which gives the passes") {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-loop-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try expect(LoopAdapter.read(folder.path) == nil, "empty folder")
            try #"{"format": "x", "num_passes": 3}"#.write(to: folder.appendingPathComponent(LoopAdapter.manifest), atomically: true, encoding: .utf8)
            let adapter = LoopAdapter.read(folder.path)
            try expectEqual(adapter?.passes, 3)
            try expectEqual(adapter?.label, "3 passes")
            try expect(LoopAdapter.searchURL(family: "Family-1B")?.absoluteString.contains("search=Looped-Family-1B") == true, "search URL")
        },
    ]
}

/// ⌘+ and ⌘−: the zoom steps.
enum ZoomTests {
    static let all: [Test] = [
        Test(name: "zoom: steps up and down and stops at the ends") {
            try expectEqual(Zoom.step(from: 1, by: 1), 1.1)
            try expectEqual(Zoom.step(from: 1, by: -1), 0.85)
            try expectEqual(Zoom.step(from: Zoom.steps.last!, by: 1), Zoom.steps.last!)
            try expectEqual(Zoom.step(from: Zoom.steps.first!, by: -1), Zoom.steps.first!)
            try expectEqual(Zoom.step(from: 1.05, by: 1), 1.1)
            try expectEqual(Zoom.step(from: 1.05, by: -1), 1.0)
        },
    ]
}

enum LoopMeasureTests {
    static let all: [Test] = [
        Test(name: "loop adapter: a looped load's memory is kept apart from the plain one's") {
            try expectEqual(SystemMemory.measureKey("/m", loop: nil), "/m")
            try expect(SystemMemory.measureKey("/m", loop: "3 passes") != "/m", "looped key differs")
            try expect(SystemMemory.measureKey("/m", loop: "2 passes") != SystemMemory.measureKey("/m", loop: "3 passes"), "per loop")
        },
        Test(name: "memory estimates: a model's figure is the median of its last 5 loads, so one load doesn't move it") {
            let key = "/test/steady-\(UUID().uuidString)"
            let gb: Int64 = 1_073_741_824
            // A figure from before there was a history counts as one earlier load.
            var measured = Prefs.allocatedMeasured; measured[key] = 21 * gb; Prefs.allocatedMeasured = measured
            var kept = SystemMemory.remember(23 * gb, resident: 500_000, key: key)
            try expectEqual(kept.allocated, 22 * gb)          // median of 21 and 23
            try expectEqual(kept.resident, 500_000)
            kept = SystemMemory.remember(21 * gb, resident: 500_000, key: key)
            try expectEqual(kept.allocated, 21 * gb)          // 21, 21, 23
            kept = SystemMemory.remember(30 * gb, resident: 100_000, key: key)
            try expectEqual(kept.allocated, 22 * gb)          // one odd load: 21, 21, 23, 30
            try expectEqual(kept.resident, 500_000)           // 500k, 500k, 100k
            for _ in 0..<5 { kept = SystemMemory.remember(25 * gb, resident: 400_000, key: key) }
            try expectEqual(kept.allocated, 25 * gb)          // only the last 5 count
            try expectEqual(Prefs.measurementHistory[key]?.allocated.count, 5)
            try expectEqual(Prefs.allocatedMeasured[key], 25 * gb)
            try expectEqual(Prefs.residentMeasured[key], 400_000)
            // A load that reports no resident figure keeps the ones before.
            kept = SystemMemory.remember(25 * gb, resident: nil, key: key)
            try expectEqual(kept.resident, 400_000)
            try expectEqual(SystemMemory.median([3, 1, 2]), 2)
            try expectEqual(SystemMemory.median([]), nil)
        },
    ]
}

enum DictationTests {
    static let all: [Test] = [
        Test(name: "dictation: what was said follows the field's text with one space") {
            try expectEqual(Dictation.join("", "Hello there."), "Hello there.")
            try expectEqual(Dictation.join("Fix the bug", "in Server.swift"), "Fix the bug in Server.swift")
            try expectEqual(Dictation.join("Fix the bug ", "now"), "Fix the bug now")
            try expectEqual(Dictation.join("Line one\n", "line two"), "Line one\nline two")
            try expectEqual(Dictation.join("Keep this", "  "), "Keep this")
        },
    ]
}

enum SpeechModelTests {
    static let all: [Test] = [
        Test(name: "speech models: the helper's list reads, and languages decide what a model hears") {
            let json = #"[{"id":"v3","name":"Parakeet TDT 0.6B v3","repo":"r","path":"/p","runsHere":true,"installed":false,"languages":["en","de","fr"],"bytes":483000000,"downloads":9},{"id":"ja","name":"Parakeet 0.6B Japanese","repo":"r","path":"/q","runsHere":true,"installed":true,"languages":["ja"]},{"id":"x","name":"X","repo":"r","path":"/x","runsHere":false,"needs":"macOS 15","installed":false}]"#
            let models = try JSONDecoder().decode([SpeechModel].self, from: Data(json.utf8))
            try expectEqual(models.count, 3)
            try expectEqual(models[0].covers("en"), true)
            try expectEqual(models[1].covers("en"), false)
            try expectEqual(models[2].covers("en"), nil)
            try expectEqual(models[0].languageSummary, "3 languages")
            try expect(models[1].languageSummary != nil, "one language is named")
        },
    ]
}

import AVFoundation

enum SpeechAudioTests {
    static let all: [Test] = [
        Test(name: "speech models: microphone audio becomes 16 kHz mono, buffer by buffer, without losing time") {
            let mic = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            let converter = AVAudioConverter(from: mic, to: ModelDictation.helperFormat)!
            var total = 0
            for chunk in 0..<36 {  // 36 buffers of 4,000 frames: 3 seconds
                let buffer = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: 4_000)!
                buffer.frameLength = 4_000
                for channel in 0..<2 {
                    for i in 0..<4_000 { buffer.floatChannelData![channel][i] = sin(Float(chunk * 4_000 + i) * 0.05) * 0.3 }
                }
                total += (ModelDictation.samples(buffer, converter: converter, to: ModelDictation.helperFormat)?.count ?? 0) / 4
            }
            try expect(abs(total - 48_000) < 480, "3 s at 16 kHz is 48,000 samples, got \(total)")
        },
        // Opt-in, with a downloaded model: NEARLOOP_SPEECH_HELPER (the helper), NEARLOOP_SPEECH_MODEL (its id),
        // NEARLOOP_SPEECH_CLIP (an audio file in any format) and NEARLOOP_SPEECH_EXPECT (its words).
        Test(name: "speech models: a recording goes through the app's conversion and the helper to its words", timeout: 120) {
            let env = ProcessInfo.processInfo.environment
            guard let helper = env["NEARLOOP_SPEECH_HELPER"], let model = env["NEARLOOP_SPEECH_MODEL"],
                  let clip = env["NEARLOOP_SPEECH_CLIP"], let expected = env["NEARLOOP_SPEECH_EXPECT"] else { return }
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: clip))
            let converter = AVAudioConverter(from: file.processingFormat, to: ModelDictation.helperFormat)!
            let process = Process()
            process.executableURL = URL(fileURLWithPath: helper)
            process.arguments = ["listen", model, SpeechCatalog.folder.path]
            let stdin = Pipe(), stdout = Pipe()
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            while file.framePosition < file.length {
                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096)!
                try file.read(into: buffer, frameCount: 4_096)
                if let data = ModelDictation.samples(buffer, converter: converter, to: ModelDictation.helperFormat) {
                    var count = UInt32(data.count).littleEndian
                    try stdin.fileHandleForWriting.write(contentsOf: Data(bytes: &count, count: 4) + data)
                }
            }
            // A count of 0 ends the dictation; closing the input then ends the helper.
            var end = UInt32(0)
            try stdin.fileHandleForWriting.write(contentsOf: Data(bytes: &end, count: 4))
            try stdin.fileHandleForWriting.close()
            let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            let final = out.split(separator: "\n").compactMap { line -> String? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      object["final"] as? Bool == true else { return nil }
                return object["text"] as? String
            }.last
            try expectEqual(final, expected)
        },
    ]
}

enum HelperLinesTests {
    static let all: [Test] = [
        Test(name: "speech models: the helper's lines are read whole, even when they arrive in pieces") {
            let lines = HelperLines(Pipe()) { _ in }
            try expectEqual(lines.take(Data(#"{"progress":0.5}"#.utf8)).count, 0)
            let objects = lines.take(Data("\n{\"error\":\"x\"}\n{\"te".utf8))
            try expectEqual(objects.count, 2)
            try expectEqual(objects[0]["progress"] as? Double, 0.5)
            try expectEqual(lines.take(Data("xt\":\"hi\"}\n".utf8)).first?["text"] as? String, "hi")
        },
        Test(name: "speech models: a helper that fails has its error read, though its exit can be reported first") {
            final class Seen: @unchecked Sendable { var error: String? }
            let started = Date()
            for _ in 0..<30 {
                // Output longer than a pipe holds, as a download's progress is: without the wait, its exit was
                // reported before its last line had been read, and the error was lost on an early run.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", #"yes '{"progress": 0.5}' | head -n 3000; printf '{"error": "No space left"}\n'; exit 1"#]
                let out = Pipe()
                process.standardOutput = out
                let lines = HelperLines(out) { _ in }
                let seen = Seen()
                let finished = DispatchSemaphore(value: 0)
                process.terminationHandler = { process in
                    if process.terminationStatus != 0 { lines.waitForEnd() }
                    seen.error = lines.error
                    finished.signal()
                }
                try process.run()
                finished.wait()
                try expectEqual(seen.error, "No space left")
            }
            // The end of the output is what lets each wait go, not its two-second limit.
            try expect(Date().timeIntervalSince(started) < 10, "the output's end arrives")
        },
    ]
}

enum SpeechCatalogTests {
    static let all: [Test] = [
        Test(name: "speech models: offline, the list keeps what Hugging Face said last time, and what is on the Mac now") {
            let earlier = [SpeechModel(id: "v3", name: "V3", repo: "r", path: "/p", runsHere: true, installed: false,
                                       languages: ["en"], downloads: 9, bytes: 100)]
            let offline = [SpeechModel(id: "v3", name: "V3", repo: "r", path: "/p", runsHere: true, installed: true, installedBytes: 120)]
            let merged = SpeechCatalog.filling(offline, from: earlier)
            try expectEqual(merged[0].bytes, 100)
            try expectEqual(merged[0].languages ?? [], ["en"])
            try expectEqual(merged[0].installed, true)
            try expectEqual(merged[0].installedBytes, 120)
        },
    ]
}

enum ChatThinkingTests {
    static let all: [Test] = [
        Test(name: "chat thinking: the menu offers the model's own levels, and a level it lacks becomes the nearest") {
            let levels = ThinkingOptions(levels: ["low", "high", "xhigh"])
            try expectEqual(ChatThinking.choices(levels), ["none", "auto", "low", "high", "xhigh"])
            try expectEqual(ChatThinking.choices(ThinkingOptions(levels: [])), ["none", "auto", "high"])
            try expectEqual(ChatThinking.title("high", ThinkingOptions(levels: [])), "On")
            try expectEqual(ChatThinking.title("xhigh", levels), "Extra High")
            try expectEqual(ChatThinking.resolve("medium", levels), "low")        // equally near: the lower
            try expectEqual(ChatThinking.resolve("max", levels), "xhigh")
            try expectEqual(ChatThinking.resolve("xhigh", ThinkingOptions(levels: ["low", "medium", "high"])), "high")
            try expectEqual(ChatThinking.resolve("none", levels), "none")
            try expectEqual(ChatThinking.migrated("off"), "none")
            try expectEqual(ChatThinking.migrated("high"), "high")
        },
        Test(name: "chat thinking: a request asks for exactly what was picked") {
            try expectEqual(ChatThinking.fields("high", thinks: true)["reasoning_effort"] as? String, "high")
            try expect(ChatThinking.fields("high", thinks: true)["chat_template_kwargs"] == nil, "no switch beside a level")
            try expectEqual(ChatThinking.fields("none", thinks: false)["reasoning_effort"] as? String, "none")
            let auto = ChatThinking.fields("auto", thinks: true)
            try expect(auto["reasoning_effort"] == nil, "Auto leaves the effort to the template")
            try expectEqual((auto["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], true)
            try expectEqual(ChatThinking.thinks("none", about: nil), false)
            try expectEqual(ChatThinking.thinks("low", about: nil), true)
        },
    ]
}
