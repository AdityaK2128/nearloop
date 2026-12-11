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
