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
        Test(name: "dictate anywhere: ⌘V is the key that prints v with ⌘ on this Mac's layout") {
            guard let code = KeyLayout.keyCode(printing: "v") else { throw TestFailure(description: "no key prints v") }
            try expectEqual(KeyLayout.printed(code, command: true), "v")
            try expect(!Shortcut.dictation.display.isEmpty && Shortcut.dictation.display.hasPrefix("⌥"), "⌥ and a key")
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
}
