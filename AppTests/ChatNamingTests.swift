import Foundation

/// Chats named by the loaded model from their first exchange, and one-line chats hidden after a week.
enum ChatNamingTests {
    static func chat(_ turns: [(ChatMessage.Role, String)], updated: Date = Date()) -> Conversation {
        var chat = Conversation()
        chat.messages = turns.map { ChatMessage(role: $0.0, text: $0.1) }
        chat.updated = updated
        return chat
    }

    static let all: [Test] = [
        Test(name: "chat names: the model's answer becomes a title without its thinking, label, quotes or full stop") {
            try expectEqual(ChatStore.cleanTitle("Swift Concurrency Basics"), "Swift Concurrency Basics", "as is")
            try expectEqual(ChatStore.cleanTitle("<think>about a title</think>\n\n\"Fixing a Rust Borrow Error.\""), "Fixing a Rust Borrow Error", "thinking and quotes")
            try expectEqual(ChatStore.cleanTitle("Title: **Trip to Kyoto**"), "Trip to Kyoto", "label and bold")
            try expectEqual(ChatStore.cleanTitle("thinking it over\n</think>\nGreeting"), "Greeting", "thinking without its opening tag")
            try expectEqual(ChatStore.cleanTitle("   \n "), nil, "nothing")
            try expectEqual(ChatStore.cleanTitle(String(repeating: "word ", count: 30)), nil, "a paragraph isn't a title")
            try expectEqual(ChatStore.cleanTitle("A really quite long title about many separate things at once ok")?.count, 48, "cut to the history's length")
        },
        Test(name: "chat names: named from the first question and the reply to it, once both are there") {
            let pair = ChatStore.firstExchange(chat([(.user, "hi"), (.assistant, "Hello! How can I help?"), (.user, "rust lifetimes")]))
            try expectEqual(pair?.question, "hi", "first question")
            try expectEqual(pair?.answer, "Hello! How can I help?", "its reply")
            try expect(ChatStore.firstExchange(chat([(.user, "hi")])) == nil, "no reply yet")
            var failed = chat([(.user, "hi")])
            failed.messages.append(ChatMessage(role: .assistant, error: "The model couldn’t answer"))
            try expect(ChatStore.firstExchange(failed) == nil, "a failed reply names nothing")
            try expectEqual(ChatStore.firstExchange(chat([(.user, String(repeating: "x", count: 5_000)), (.assistant, "ok")]))?.question.count, 1_200, "cut")
        },
        Test(name: "chat names: new chats aren't named yet, and the model is asked for a short title") {
            try expect(chat([(.user, "hi")]).named == nil, "new chats aren't named")
            try expect(ChatStore.namingInstruction.contains("2 to 6 words"), "short titles asked for")
        },
        Test(name: "chat history: a one-liner untouched for a week is hidden; longer chats and recent ones stay") {
            let old = Date().addingTimeInterval(-8 * 24 * 3600), recent = Date().addingTimeInterval(-2 * 24 * 3600)
            try expect(chat([(.user, "hi"), (.assistant, "Hello!")], updated: old).isStaleOneLiner(), "old hi")
            try expect(!chat([(.user, "hi"), (.assistant, "Hello!")], updated: recent).isStaleOneLiner(), "recent hi")
            try expect(!chat([(.user, "hi"), (.assistant, "Hello!"), (.user, "tell me about Swift")], updated: old).isStaleOneLiner(), "two questions")
            try expect(!chat([(.user, String(repeating: "long question ", count: 10))], updated: old).isStaleOneLiner(), "one long question")
            var withImage = chat([(.user, "what's this")], updated: old)
            withImage.messages[0].images = [Data([1])]
            try expect(!withImage.isStaleOneLiner(), "a question with an image")
        },
        Test(name: "chat history: naming is on and hiding is off until changed") {
            defer { [Prefs.chatAutoNamesKey, Prefs.chatHideOneLinersKey].forEach { Prefs.defaults.removeObject(forKey: $0) } }
            try expect(Prefs.chatAutoNames, "on by default")
            Prefs.defaults.set(false, forKey: Prefs.chatAutoNamesKey)
            try expect(!Prefs.chatAutoNames, "turned off")
            try expect(Prefs.defaults.object(forKey: Prefs.chatHideOneLinersKey) == nil, "hiding off: nothing stored")
        },
    ]
}
