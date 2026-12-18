import AppKit
import CryptoKit
import Foundation

/// How much the model thinks in Nearloop's own chats (Chat, Quick Chat, Remote Chat): Off, Auto, or one of the
/// levels the model's own files offer (`Thinking.options`), the same ones Home offers the agents. Home's setting
/// leaves these chats alone (`Gateway`), so what is picked here is what the model does.
enum ChatThinking {
    static let off = Thinking.off
    static let auto = Thinking.auto
    /// Efforts from least to most, to find the nearest when a model doesn't offer the one picked before.
    static let order = ["minimal", "low", "medium", "high", "xhigh", "max"]

    /// The choices for a model, in order; a model whose thinking only turns on and off gets On, and one whose files
    /// say nothing (or no model yet) gets On as well, which asks for thinking in the fields every engine reads.
    static func choices(_ options: ThinkingOptions?) -> [String] {
        let levels = options?.levels ?? []
        return [off, auto] + (levels.isEmpty ? [Thinking.on] : levels)
    }

    /// The choice picked, as the model offers it: itself, or the nearest of its levels.
    static func resolve(_ picked: String, _ options: ThinkingOptions?) -> String {
        let offered = choices(options)
        if offered.contains(picked) { return picked }
        let levels = Array(offered.dropFirst(2))
        guard let rank = order.firstIndex(of: picked) else { return levels.last ?? auto }
        return levels.min { abs((order.firstIndex(of: $0) ?? rank) - rank) < abs((order.firstIndex(of: $1) ?? rank) - rank) } ?? auto
    }

    static func title(_ choice: String, _ options: ThinkingOptions?) -> String {
        switch choice {
        case off: return "Off"
        case auto: return "Auto"
        default:
            if (options?.levels ?? []).isEmpty { return "On" }
            let names = ["minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra High", "max": "Max"]
            return names[choice] ?? choice.capitalized
        }
    }

    static func detail(_ choice: String, _ options: ThinkingOptions?) -> String {
        switch choice {
        case off: return "Answers straight away"
        case auto: return "Thinks when the question needs it"
        default:
            let levels = options?.levels ?? []
            guard levels.count > 1, let index = levels.firstIndex(of: choice) else { return "Thinks before answering" }
            if index == 0 { return "Thinks briefly first" }
            if index == levels.count - 1 { return "Thinks longest and checks its work" }
            return "Thinks it through"
        }
    }

    /// Whether the model thinks for this message: always for a level, never Off; Auto, for questions that need reasoning.
    static func thinks(_ choice: String, about message: ChatMessage?) -> Bool {
        switch choice {
        case off: return false
        case auto:
            guard let message else { return false }
            let text = message.text.lowercased()
            if !message.images.isEmpty || !(message.files ?? []).isEmpty || text.count > 280 || text.contains("```") { return true }
            if text.range(of: #"[0-9]\s*[-+*/^=]\s*[0-9(]"#, options: .regularExpression) != nil { return true }
            let reasoning = ["why", "how does", "how do", "how would", "how can", "explain", "compare", "difference between", "versus", " vs ",
                             "plan", "design", "solve", "prove", "calculate", "debug", "fix", "optimi", "analy", "step by step", "should i",
                             "pros and cons", "trade-off", "tradeoff", "write a", "code", "function", "algorithm", "reason", "evaluate"]
            return reasoning.contains { text.contains($0) }
        default: return true
        }
    }

    /// The request's thinking fields for a choice, in the ones both engines read: reasoning_effort decides
    /// (a template switch beside it would outrank it), and Auto's thinking leaves the effort to the template.
    static func fields(_ choice: String, thinks: Bool) -> [String: Any] {
        if !thinks { return ["reasoning_effort": off, "chat_template_kwargs": ["enable_thinking": false]] }
        if choice == auto { return ["chat_template_kwargs": ["enable_thinking": true]] }
        return ["reasoning_effort": choice]
    }

    /// What was saved before levels came from the model: Off was "off".
    static func migrated(_ saved: String?) -> String? {
        saved == "off" ? off : saved
    }
}

struct ChatToolCall: Codable, Hashable {
    var id: String
    var name: String
    var arguments: String

    func argument(_ key: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])?[key] as? String
    }

    /// Adds one streamed piece of an answer's tool calls (an OpenAI delta's tool_calls) to the calls so far, by
    /// index: the first piece of a call brings its ID and name, the rest its arguments a few characters at a time.
    static func add(_ pieces: [[String: Any]], to calls: inout [Int: ChatToolCall]) {
        for piece in pieces {
            let index = piece["index"] as? Int ?? calls.count
            var call = calls[index] ?? ChatToolCall(id: "", name: "", arguments: "")
            if let id = piece["id"] as? String, !id.isEmpty { call.id = id }
            if let function = piece["function"] as? [String: Any] {
                if let name = function["name"] as? String { call.name += name }
                if let arguments = function["arguments"] as? String { call.arguments += arguments }
            }
            calls[index] = call
        }
    }
}

/// What one tool call did, shown under the reply that made it.
struct ChatStep: Codable, Hashable {
    /// `describe`: the image sidecar describing the user's attachments for a model that can't read them.
    enum Kind: String, Codable { case search, read, images, describe, other }
    let callID: String
    let kind: Kind
    let subject: String
    var results: [WebSearch.Result] = []
    /// Optional, so chats saved before image search still load.
    var images: [WebSearch.ImageResult]?
    /// What the sidecar said about the images, to read under the step.
    var text: String?
    var error: String?
    var done = false
}

struct ChatMessage: Codable, Identifiable, Hashable {
    enum Role: String, Codable { case user, assistant, tool }
    var id = UUID()
    var role: Role
    var text = ""
    var reasoning = ""
    /// JPEG images the user attached.
    var images: [Data] = []
    /// The sidecar's description of each image, when the model couldn't read them: the model gets these in the
    /// images' place, in this turn and every later one.
    var imageDescriptions: [String]?
    /// Documents the user attached (PDFs and the like); optional, so older chats load.
    var files: [ChatFile]?
    var toolCalls: [ChatToolCall] = []
    var toolCallID: String?
    var steps: [ChatStep] = []
    var error: String?
    var thinkingSeconds: Double?
    var outputTokens: Int?
    var tokensPerSecond: Double?
    /// The reply stopped at the end of the model's context (finish_reason "length"). Optional, so older chats load.
    var cutOff: Bool?
    /// Set when earlier parts of the chat were shortened so the request fit the model's context.
    var contextNote: String?
}

struct Conversation: Codable, Identifiable, Hashable {
    var id = UUID()
    var title = "New Chat"
    var created = Date()
    var updated = Date()
    var messages: [ChatMessage] = []
    /// The device it was started on, through Remote Chat; nil for a chat started on this Mac (and chats from
    /// before this was kept).
    var origin: ChatOrigin?
    /// Named by the model from its first exchange, or by the user: the title isn't replaced. Optional, so older
    /// chats load (and count as not named).
    var named: Bool?

    /// One message from the user, a short one, with nothing attached: a "hi".
    var isOneLiner: Bool {
        let asked = messages.filter { $0.role == .user }
        guard asked.count == 1, let only = asked.first else { return false }
        return only.images.isEmpty && (only.files ?? []).isEmpty && only.text.count <= Self.oneLinerLength
    }
    static let oneLinerLength = 40

    /// Hidden from the history when one-liners are hidden: a one-liner untouched for a week.
    func isStaleOneLiner(now: Date = Date()) -> Bool {
        isOneLiner && now.timeIntervalSince(updated) > 7 * 24 * 3600
    }
}

extension Prefs {
    /// Chats get a short title from the loaded model after their first reply. On by default.
    static let chatAutoNamesKey = "chatAutoNames"
    /// The history leaves out one-message chats untouched for a week. Off by default.
    static let chatHideOneLinersKey = "chatHideOneLiners"
    static var chatAutoNames: Bool { defaults.object(forKey: chatAutoNamesKey) as? Bool ?? true }
}

/// Where a chat was started, when not on this Mac: the paired device's name, and what kind of device it is.
struct ChatOrigin: Codable, Hashable {
    var device: String
    /// iphone, ipad, android, mac, windows, linux or other: what the device's browser says it runs on.
    var platform: String

    static let platforms: Set<String> = ["iphone", "ipad", "android", "mac", "windows", "linux", "other"]

    init(device: String, platform: String) {
        self.device = String(device.prefix(80))
        self.platform = Self.platforms.contains(platform) ? platform : "other"
    }

    /// The SF Symbol for the kind of device.
    var symbol: String {
        switch platform {
        case "iphone", "android": return "iphone"
        case "ipad": return "ipad"
        case "mac": return "laptopcomputer"
        case "windows", "linux": return "pc"
        default: return "globe"
        }
    }
}

/// Conversations with the loaded model, kept in Application Support/Nearloop/Chats, one file each, and the
/// loop that streams a reply, runs the web tools it asks for and streams again until it answers.
@MainActor
final class ChatStore: ObservableObject {
    static let shared = ChatStore()

    @Published private(set) var conversations: [Conversation] = []
    @Published var selectedID: UUID?
    /// The conversation a reply is being written in.
    @Published private(set) var generating: UUID?
    /// The conversation the Quick Chat window shows; it stays in the history like any other.
    @Published var quickID: UUID?
    @Published var webSearch: Bool { didSet { Prefs.defaults.set(webSearch, forKey: "chatWebSearch") } }
    /// The thinking picked for the chats (`ChatThinking`): Off, Auto or a level; `thinkingChoice` is it as the model offers it.
    @Published var thinking: String { didSet { Prefs.defaults.set(thinking, forKey: "chatThinkingLevel") } }

    /// The model the chats talk to: the loaded one, or the one that loads when a message is sent.
    var chatModel: LocalModel? {
        if let path = ServerController.shared.record?.modelPath, let model = AppStore.shared.model(at: path) { return model }
        return AppStore.shared.agentModel
    }
    var thinkingOptions: ThinkingOptions? { chatModel.flatMap(Thinking.options(for:)) }
    var thinkingChoice: String { ChatThinking.resolve(thinking, thinkingOptions) }

    private var task: Task<Void, Never>?
    /// Tool rounds per reply; the last round offers no tools, so the model has to answer.
    private let maxRounds = 6

    /// Chats sealed with the locked-chats key, whether they are unlocked now or not. Locked, they aren't read at
    /// all (not in `conversations`); unlocked, they are, until they lock again. Devices never get them.
    @Published private(set) var lockedIDs: Set<UUID> = []
    /// The locked chats are unlocked: their key, made from the password, is in memory (nowhere else).
    @Published private(set) var unlocked = false
    /// Why chats couldn't be encrypted or read, for the Chat page.
    @Published var storageProblem: String?
    private var vaultKey: SymmetricKey?

    nonisolated private static var folder: URL { AppPaths.support.appendingPathComponent("Chats") }
    nonisolated private static var vaultURL: URL { folder.appendingPathComponent("vault.json") }
    nonisolated private static func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).nlchat") }
    nonisolated private static func oldFile(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).json") }

    /// A password for locked chats has been set.
    var hasLockPassword: Bool { FileManager.default.fileExists(atPath: Self.vaultURL.path) }
    func isLocked(_ id: UUID) -> Bool { lockedIDs.contains(id) }
    /// The chats a paired device may see: all but the locked ones.
    var deviceConversations: [Conversation] { conversations.filter { !lockedIDs.contains($0.id) } }

    private init() {
        webSearch = Prefs.defaults.object(forKey: "chatWebSearch") as? Bool ?? true
        // The earlier on/off switch carries over: off stays off, on becomes Auto.
        thinking = ChatThinking.migrated(Prefs.defaults.string(forKey: "chatThinkingLevel"))
            ?? ((Prefs.defaults.object(forKey: "chatThinking") as? Bool) == false ? ChatThinking.off : ChatThinking.auto)
        // Chats (with their images) are read off the main thread, so opening Chat or Quick Chat doesn't stall.
        Task {
            let loaded = await Task.detached { Self.readAll() }.value
            // Anything started before the files were read is kept.
            let current = Set(conversations.map(\.id))
            conversations = (conversations + loaded.chats.filter { !current.contains($0.id) }).sorted { $0.updated > $1.updated }
            lockedIDs.formUnion(loaded.locked)
            if let problem = loaded.problem { storageProblem = problem }
        }
        // Unlocked chats lock again when the Mac sleeps or its screen locks.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in Task { @MainActor in ChatStore.shared.lockLocked() } }
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            Task { @MainActor in ChatStore.shared.lockLocked() }
        }
    }

    /// Reads every chat that opens with this Mac's key, and notes the locked ones. Chats saved before encryption
    /// are sealed now, and their readable files go once the sealed ones read back.
    nonisolated private static func readAll() -> (chats: [Conversation], locked: Set<UUID>, problem: String?) {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        Attachments.clearOpened()
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        var chats: [UUID: Conversation] = [:], locked = Set<UUID>(), problem: String?
        let key: SymmetricKey?
        do { key = try ChatCrypto.deviceKey() } catch { key = nil; problem = error.localizedDescription }
        for url in files where url.pathExtension == "nlchat" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: url) else { continue }
            switch ChatCrypto.seal(of: data) {
            case .vault: locked.insert(id)
            case .device:
                guard let key else { continue }
                if let plain = try? ChatCrypto.open(data, id: id, key: key), let chat = try? decoder.decode(Conversation.self, from: plain) {
                    chats[id] = chat
                } else {
                    problem = "Some chats couldn’t be decrypted with this Mac’s chat key, so they aren’t shown."
                }
            case nil: continue
            }
        }
        for url in files where url.pathExtension == "json" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            // Sealed already (a launch that stopped part-way): the readable copy only goes.
            if chats[id] != nil || locked.contains(id) { try? fm.removeItem(at: url); continue }
            guard let chat = try? decoder.decode(Conversation.self, from: Data(contentsOf: url)) else { continue }
            chats[id] = chat
            guard let key, let plain = try? encoder.encode(chat),
                  let sealed = try? ChatCrypto.seal(plain, id: id, as: .device, key: key),
                  (try? sealed.write(to: file(id), options: .atomic)) != nil,
                  let back = try? Data(contentsOf: file(id)), (try? ChatCrypto.open(back, id: id, key: key)) == plain else { continue }
            try? fm.removeItem(at: url)
        }
        if key != nil { Attachments.sealOld() }
        return (Array(chats.values), locked, problem)
    }

    /// When the app quits mid-reply: keep what was written.
    func saveInProgress() {
        if let generating { save(generating) }
        Attachments.clearOpened()
    }

    /// Opens an attached file's original on this Mac.
    func open(_ file: ChatFile) { Attachments.open(file, vaultKey: vaultKey) }

    var selected: Conversation? { conversations.first { $0.id == selectedID } }
    var busy: Bool { generating != nil }

    // MARK: Conversations

    func newChat() {
        if let current = selected, current.messages.isEmpty { return }
        selectedID = nil
    }

    func rename(_ id: UUID, to title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let index = index(of: id) else { return }
        conversations[index].title = clean
        conversations[index].named = true
        save(id)
    }

    func delete(_ id: UUID) {
        if generating == id { stop() }
        if let conversation = conversations.first(where: { $0.id == id }) {
            Attachments.remove(conversation.messages.flatMap { $0.files ?? [] })
        }
        conversations.removeAll { $0.id == id }
        lockedIDs.remove(id)
        try? FileManager.default.removeItem(at: Self.file(id))
        try? FileManager.default.removeItem(at: Self.oldFile(id))
        if selectedID == id { selectedID = conversations.first?.id }
    }

    private func index(of id: UUID) -> Int? { conversations.firstIndex { $0.id == id } }

    /// Writes a chat sealed: with the locked-chats key when it is locked, else this Mac's. Should the keychain
    /// refuse this Mac's key, the chat is kept readable rather than lost, and sealed at the next launch.
    private func save(_ id: UUID) {
        guard let conversation = conversations.first(where: { $0.id == id }),
              let plain = try? JSONEncoder().encode(conversation) else { return }
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        if lockedIDs.contains(id) {
            guard let vaultKey, let sealed = try? ChatCrypto.seal(plain, id: id, as: .vault, key: vaultKey) else { return }
            try? sealed.write(to: Self.file(id), options: .atomic)
            try? FileManager.default.removeItem(at: Self.oldFile(id))
            return
        }
        do {
            let sealed = try ChatCrypto.seal(plain, id: id, as: .device, key: ChatCrypto.deviceKey())
            try sealed.write(to: Self.file(id), options: .atomic)
            try? FileManager.default.removeItem(at: Self.oldFile(id))
        } catch {
            storageProblem = error.localizedDescription
            try? plain.write(to: Self.oldFile(id), options: .atomic)
        }
    }

    // MARK: Locked chats

    struct LockFailure: LocalizedError { var errorDescription: String? }

    /// Sets the password for locked chats, the first time one is locked, and unlocks them.
    func setLockPassword(_ password: String) async throws {
        guard !hasLockPassword else { throw LockFailure(errorDescription: "A password for locked chats is set already.") }
        let (vault, key) = try await Task.detached { try ChatCrypto.makeVault(password: password) }.value
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(vault).write(to: Self.vaultURL, options: .atomic)
        vaultKey = key
        unlocked = true
    }

    private func readVault() throws -> ChatCrypto.Vault {
        guard let data = try? Data(contentsOf: Self.vaultURL), let vault = try? JSONDecoder().decode(ChatCrypto.Vault.self, from: data) else {
            throw LockFailure(errorDescription: "No password for locked chats is set.")
        }
        return vault
    }

    /// Unlocks the locked chats with the password: they are read and shown until they lock again. False when
    /// the password is wrong.
    func unlockLocked(_ password: String) async throws -> Bool {
        if unlocked { return true }
        let vault = try readVault()
        guard let key = try await Task.detached(operation: { try ChatCrypto.unwrap(vault, password: password) }).value else { return false }
        let ids = lockedIDs
        let (chats, failed) = await Task.detached { () -> ([Conversation], Int) in
            var chats: [Conversation] = [], failed = 0
            for id in ids {
                guard let data = try? Data(contentsOf: Self.file(id)), let plain = try? ChatCrypto.open(data, id: id, key: key),
                      let chat = try? JSONDecoder().decode(Conversation.self, from: plain) else { failed += 1; continue }
                chats.append(chat)
            }
            return (chats, failed)
        }.value
        vaultKey = key
        unlocked = true
        let current = Set(conversations.map(\.id))
        conversations = (conversations + chats.filter { !current.contains($0.id) }).sorted { $0.updated > $1.updated }
        if failed > 0 { storageProblem = "\(failed) locked chat\(failed == 1 ? "" : "s") couldn’t be decrypted." }
        return true
    }

    /// Locks the locked chats again: they leave memory with their key, and opened copies of their files go. A
    /// reply being written in one stops, and what it wrote is kept.
    func lockLocked() {
        guard unlocked else { return }
        if let generating, lockedIDs.contains(generating) {
            save(generating)
            stop()
        }
        conversations.removeAll { lockedIDs.contains($0.id) }
        if let selectedID, lockedIDs.contains(selectedID) { self.selectedID = nil }
        if let quickID, lockedIDs.contains(quickID) { self.quickID = nil }
        vaultKey = nil
        unlocked = false
        Attachments.clearOpened()
    }

    /// Locks one chat (the locked chats must be unlocked, or have no password yet).
    func lock(_ id: UUID) {
        guard unlocked, let vaultKey, let conversation = conversations.first(where: { $0.id == id }) else { return }
        lockedIDs.insert(id)
        save(id)
        Attachments.reseal(conversation.messages.flatMap { $0.files ?? [] }, as: .vault, vaultKey: vaultKey)
    }

    /// Takes the lock off one chat: it is sealed with this Mac's key again, and devices see it.
    func removeLock(_ id: UUID) {
        guard unlocked, lockedIDs.contains(id), let conversation = conversations.first(where: { $0.id == id }) else { return }
        lockedIDs.remove(id)
        save(id)
        Attachments.reseal(conversation.messages.flatMap { $0.files ?? [] }, as: .device, vaultKey: vaultKey)
    }

    /// Replaces the password; the chats stay sealed with the same key. False when the current one is wrong.
    func changeLockPassword(from old: String, to new: String) async throws -> Bool {
        let vault = try readVault()
        let changed = try await Task.detached { () -> ChatCrypto.Vault? in
            guard let key = try ChatCrypto.unwrap(vault, password: old) else { return nil }
            return try ChatCrypto.wrap(key, password: new)
        }.value
        guard let changed else { return false }
        try JSONEncoder().encode(changed).write(to: Self.vaultURL, options: .atomic)
        return true
    }

    /// Deletes every locked chat, their files and the password: the only way on when the password is forgotten.
    func eraseLocked() {
        lockLocked()
        for id in lockedIDs {
            try? FileManager.default.removeItem(at: Self.file(id))
        }
        Attachments.eraseLocked()
        try? FileManager.default.removeItem(at: Self.vaultURL)
        lockedIDs = []
    }

    // MARK: Sending

    /// From the Chat page: into the open conversation, or a new one that becomes the open one.
    func send(_ text: String, images: [Data], files: [ChatFile] = []) {
        if let id = post(text, images: images, files: files, into: selectedID, quick: false) { selectedID = id }
    }

    /// From a paired phone (Remote): into the conversation it has open, or a new one, leaving this Mac's Chat
    /// page where it is. Nil when a reply is being written already.
    func sendRemote(_ text: String, images: [Data], files: [ChatFile], into target: UUID?, origin: ChatOrigin) -> UUID? {
        // A device never writes into a locked chat, nor learns it is there.
        if let target, lockedIDs.contains(target) { return nil }
        return post(text, images: images, files: files, into: target, quick: false, origin: origin)
    }

    /// From the Quick Chat window: into its conversation while that is recent, else a new one.
    func sendQuick(_ text: String, images: [Data] = []) {
        let recent = quickID.flatMap { id in conversations.first { $0.id == id } }.map { Date().timeIntervalSince($0.updated) < 15 * 60 } ?? false
        if let id = post(text, images: images, into: recent ? quickID : nil, quick: true) { quickID = id }
    }

    private func post(_ text: String, images: [Data], files: [ChatFile] = [], into target: UUID?, quick: Bool,
                      origin: ChatOrigin? = nil) -> UUID? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !text.isEmpty || !images.isEmpty || !files.isEmpty else { return nil }
        let id: UUID
        if let target, index(of: target) != nil {
            id = target
        } else {
            var conversation = Conversation()
            conversation.origin = origin
            conversation.title = Self.title(for: !text.isEmpty ? text : files.first?.name ?? "Image")
            conversations.insert(conversation, at: 0)
            id = conversation.id
        }
        guard let index = index(of: id) else { return nil }
        var message = ChatMessage(role: .user, text: text, images: images)
        if !files.isEmpty { message.files = files }
        if lockedIDs.contains(id), !files.isEmpty { Attachments.reseal(files, as: .vault, vaultKey: vaultKey) }
        conversations[index].messages.append(message)
        conversations[index].updated = Date()
        moveToTop(id)
        save(id)
        reply(in: id, quick: quick)
        return id
    }

    /// Writes the last reply again: everything after the last message the user sent goes.
    func regenerate(in id: UUID? = nil) {
        guard !busy, let id = id ?? selectedID, let index = index(of: id),
              let last = conversations[index].messages.lastIndex(where: { $0.role == .user }) else { return }
        conversations[index].messages.removeSubrange((last + 1)...)
        reply(in: id, quick: id == quickID)
    }

    func stop() {
        task?.cancel()
    }

    private func moveToTop(_ id: UUID) {
        guard let index = index(of: id), index > 0 else { return }
        conversations.insert(conversations.remove(at: index), at: 0)
    }

    nonisolated static func title(for text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 48 ? String(line.prefix(47)).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// A Quick Chat uses the loaded model, else loads the one chosen for it in Settings › Quick Chat.
    private func reply(in id: UUID, quick: Bool) {
        generating = id
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.generating = nil; self.save(id) }
            // A model found out to drop the attached images (the engine's log says so after the first reply) gets
            // the turn again with the sidecar's descriptions, once.
            if await self.converse(in: id, quick: quick, afterRefusal: false) {
                _ = await self.converse(in: id, quick: quick, afterRefusal: true)
            }
            if Prefs.chatAutoNames { self.name(id) }
        }
    }

    // MARK: Naming

    /// The model being named with: one at a time, so naming many chats doesn't crowd the engine.
    @Published private(set) var naming: UUID?
    private var namingQueue: [UUID] = []

    /// A model is answering: loaded here, or another app's server on the port.
    var modelRunning: Bool { [.ready, .external].contains(ServerController.shared.phase) }

    /// Gives a chat a short title from its first exchange, with the model that's running; nothing loads for it.
    /// A chat the user or the model named already keeps its title unless `again`.
    func name(_ id: UUID, again: Bool = false) {
        guard let chat = conversations.first(where: { $0.id == id }), again || chat.named != true,
              Self.firstExchange(chat) != nil, !namingQueue.contains(id), naming != id else { return }
        namingQueue.append(id)
        nameNext()
    }

    /// Names every chat not named yet that has an exchange to name it from.
    func nameAll() {
        for chat in conversations where chat.named != true && Self.firstExchange(chat) != nil { name(chat.id) }
    }

    var unnamedCount: Int { conversations.filter { $0.named != true && Self.firstExchange($0) != nil }.count }

    private func nameNext() {
        guard naming == nil, modelRunning, !namingQueue.isEmpty else { return }
        let id = namingQueue.removeFirst()
        guard let chat = conversations.first(where: { $0.id == id }), let exchange = Self.firstExchange(chat) else { return nameNext() }
        naming = id
        Task {
            let title = try? await requestTitle(exchange)
            if let title, let index = index(of: id) {
                conversations[index].title = title
                conversations[index].named = true
                save(id)
            }
            naming = nil
            nameNext()
        }
    }

    /// The chat's first question and the reply to it, each cut to a length that names it well enough.
    nonisolated static func firstExchange(_ chat: Conversation) -> (question: String, answer: String)? {
        guard let first = chat.messages.firstIndex(where: { $0.role == .user }) else { return nil }
        let question = chat.messages[first].text.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = chat.messages[(first + 1)...].first { $0.role == .assistant && $0.error == nil && !$0.text.isEmpty }?.text
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !question.isEmpty, !answer.isEmpty else { return nil }
        return (String(question.prefix(1_200)), String(answer.prefix(1_200)))
    }

    nonisolated static let namingInstruction = """
        Write a short title for this conversation: 2 to 6 words, in the conversation's language, naming what it is \
        about. Reply with the title alone: no quotes, no "Title:", no full stop.
        """

    private func requestTitle(_ exchange: (question: String, answer: String)) async throws -> String? {
        let server = ServerController.shared
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/v1/chat/completions")!, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Nearloop/\(Updater.currentVersion)", forHTTPHeaderField: "User-Agent")
        if !server.apiKey.isEmpty { request.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization") }
        request.setValue("chat", forHTTPHeaderField: Gateway.ownThinkingHeader)
        var body: [String: Any] = [
            "model": server.record?.apiId ?? "local",
            "messages": [
                ["role": "system", "content": Self.namingInstruction],
                ["role": "user", "content": "User: \(exchange.question)\n\nAssistant: \(exchange.answer)"],
            ],
            "stream": false,
            "max_tokens": 40,
            "temperature": 0.3,
        ]
        // No thinking: a title needs none, and a thinking model would spend its few tokens there.
        body.merge(ChatThinking.fields(ChatThinking.off, thinks: false)) { $1 }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = ((object["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]),
              let content = message["content"] as? String else { return nil }
        return Self.cleanTitle(content)
    }

    /// The model's answer as a title: its thinking, a "Title:" label, quotes, markdown and a closing full stop
    /// taken off; nil when nothing sensible is left.
    nonisolated static func cleanTitle(_ raw: String) -> String? {
        var text = raw
        while let open = text.range(of: "<think>"), let close = text.range(of: "</think>", range: open.upperBound..<text.endIndex) {
            text.removeSubrange(open.lowerBound..<close.upperBound)
        }
        if let close = text.range(of: "</think>") { text = String(text[close.upperBound...]) }
        guard var line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else {
            return nil
        }
        if let colon = line.range(of: "title:", options: [.caseInsensitive, .anchored]) { line = String(line[colon.upperBound...]) }
        let wrappers = CharacterSet(charactersIn: "\"'“”‘’`*#_ ")
        line = line.trimmingCharacters(in: wrappers)
        while let last = line.last, ".:;!".contains(last) { line.removeLast() }
        line = line.trimmingCharacters(in: wrappers)
        guard !line.isEmpty, line.count <= 80 else { return nil }
        return title(for: line)
    }

    /// One reply: loads the model if need be, describes attached images the model can't read, then streams,
    /// running the web tools the model asks for until it answers. True when the reply has to be made again
    /// because the model turned out not to read the images it was sent.
    private func converse(in id: UUID, quick: Bool, afterRefusal: Bool) async -> Bool {
        do {
            try await AppStore.shared.ensureServer(purpose: quick ? "Quick Chat" : "Chat", context: Self.context,
                                                   model: quick ? AppStore.shared.quickChatModel : nil)
            try Task.checkCancellation()
        } catch is CancellationError {
            // Stopped while the model loaded; the model keeps loading for next time.
            append(ChatMessage(role: .assistant, error: "Stopped."), to: id)
            return false
        } catch {
            append(ChatMessage(role: .assistant, error: error.localizedDescription), to: id)
            return false
        }
        // The image sidecar: a model that can't read the attached images gets their descriptions instead.
        var pending: UUID?
        let question = conversations.first { $0.id == id }?.messages.last { $0.role == .user }
        let attached = question.map { !$0.images.isEmpty && $0.imageDescriptions == nil } ?? false
        let support = imageSupport()
        if let question, attached, ImageSidecar.enabled, afterRefusal || support == false {
            guard let messageID = append(ChatMessage(role: .assistant), to: id) else { return false }
            pending = messageID
            await describeImages(of: question.id, in: id, from: messageID)
            if Task.isCancelled { update(id, messageID) { $0.error = "Stopped." }; return false }
        }
        // Whether the first reply is to be watched for the engine dropping the images: only when nothing says yet
        // whether this model reads them (the log settles it after the first request), and the sidecar did not run
        // this turn (a describe step that failed stays on the reply, and its turn is not made again).
        let watchForRefusal = attached && pending == nil && !afterRefusal && ImageSidecar.enabled && support == nil
        let refusedBefore = ServerController.shared.stats.imagesRefused
        // Failed searches in a row: after two, the model answers with what it has instead of trying again.
        var failures = 0, finishedRetry = false
        for round in 0..<(maxRounds + 1) {
            let tools = webSearch && round < maxRounds - 1 && failures < 2 && !finishedRetry
            let messageID: UUID
            if let reused = pending { messageID = reused; pending = nil } else {
                guard let fresh = append(ChatMessage(role: .assistant), to: id) else { return false }
                messageID = fresh
            }
            let calls: [ChatToolCall]
            do {
                calls = try await stream(id, into: messageID, tools: tools, finishing: webSearch && !tools, searchFailed: failures >= 2)
            } catch is CancellationError {
                update(id, messageID) { if $0.text.isEmpty && $0.reasoning.isEmpty { $0.error = "Stopped." } }
                return false
            } catch let error as URLError where error.code == .cancelled {
                update(id, messageID) { if $0.text.isEmpty && $0.reasoning.isEmpty { $0.error = "Stopped." } }
                return false
            } catch {
                update(id, messageID) { $0.error = error.localizedDescription }
                return false
            }
            // The first request carried the images: did the engine drop them? Then this model can't read images;
            // remember that, take the reply back, and let the sidecar describe them.
            if round == 0, watchForRefusal, let question, await imagesRefused(since: refusedBefore) {
                if let index = index(of: id), let at = conversations[index].messages.firstIndex(where: { $0.id == question.id }) {
                    conversations[index].messages.removeSubrange((at + 1)...)
                }
                return true
            }
            // A last round that wrote no answer (only a call as text, now hidden) gets one more try.
            if !tools, webSearch, !finishedRetry, let message = message(id, messageID), message.text.isEmpty, message.toolCalls.isEmpty {
                finishedRetry = true
                conversations[index(of: id)!].messages.removeAll { $0.id == messageID }
                continue
            }
            guard tools, !calls.isEmpty else { return false }
            for call in calls {
                if Task.isCancelled { return false }
                if await run(call, in: id, from: messageID) { failures = 0 } else { failures += 1 }
            }
        }
        return false
    }

    // MARK: Image sidecar

    /// Whether the loaded model reads images: true, false, or nil when nothing says yet. The engine's log is the
    /// authority (", images on" at engine ready; a request's images "left out"); what it said last time about this
    /// model is remembered; a model without a vision tower in its config can't read images at all.
    func imageSupport() -> Bool? {
        let server = ServerController.shared
        guard server.running else { return nil }
        let path = server.record?.modelPath
        if server.owned, let known = server.stats.readsImages {
            if let path, Prefs.modelReadsImages[path] != known { var all = Prefs.modelReadsImages; all[path] = known; Prefs.modelReadsImages = all }
            return known
        }
        guard let path else { return nil }
        if let remembered = Prefs.modelReadsImages[path] { return remembered }
        if let model = AppStore.shared.model(at: path), !model.vision { return false }
        return nil
    }

    /// Whether the engine dropped a request's images since `count`: its log is read again, with a moment's grace
    /// for the line to land, and the model is remembered as one that can't read images.
    private func imagesRefused(since count: Int) async -> Bool {
        let server = ServerController.shared
        guard server.owned else { return false }
        for _ in 0..<6 {
            server.refreshLog()
            if server.stats.imagesRefused > count { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard server.stats.imagesRefused > count else { return false }
        if let path = server.record?.modelPath { var all = Prefs.modelReadsImages; all[path] = false; Prefs.modelReadsImages = all }
        return true
    }

    /// Has the sidecar describe the user's images, with their question and a line about the conversation; the
    /// descriptions are kept on the message, and a step under the reply says what the sidecar saw.
    private func describeImages(of userID: UUID, in id: UUID, from messageID: UUID) async {
        guard let index = index(of: id), let at = conversations[index].messages.firstIndex(where: { $0.id == userID }) else { return }
        let question = conversations[index].messages[at]
        let callID = "describe-\(UUID().uuidString.prefix(8))"
        update(id, messageID) { $0.steps.append(ChatStep(callID: callID, kind: .describe, subject: ImageSidecar.modelName)) }
        do {
            let descriptions = try await ImageSidecar.describe(question.images, question: question.text, context: sidecarContext(id, before: userID))
            if let index = self.index(of: id), let at = conversations[index].messages.firstIndex(where: { $0.id == userID }) {
                conversations[index].messages[at].imageDescriptions = descriptions
            }
            step(id, messageID, callID) { $0.text = descriptions.joined(separator: "\n\n"); $0.done = true }
        } catch {
            step(id, messageID, callID) { $0.error = error.localizedDescription; $0.done = true }
        }
        save(id)
    }

    /// What the vision model should know: who is asking and why, and the last few turns before the question.
    private func sidecarContext(_ id: UUID, before userID: UUID) -> String {
        var line = "The user is chatting with a text-only AI assistant in Nearloop, a Mac app, and attached this image to their message. The assistant will answer from your description alone, so cover what the question needs and transcribe any text, numbers and labels exactly."
        guard let conversation = conversations.first(where: { $0.id == id }), let at = conversation.messages.firstIndex(where: { $0.id == userID }) else { return line }
        let recent = conversation.messages[..<at].filter { $0.role != .tool && !$0.text.isEmpty }.suffix(3).map { message in
            let text = message.text.replacingOccurrences(of: "\n", with: " ")
            return (message.role == .user ? "User: " : "Assistant: ") + (text.count > 200 ? String(text.prefix(200)) + "…" : text)
        }
        if !recent.isEmpty { line += " Earlier in the conversation: " + recent.joined(separator: " / ") }
        return line
    }

    /// A user message as text for the model: its words, and in place of images it couldn't read, their descriptions.
    nonisolated static func textWithDescriptions(_ message: ChatMessage, fileLimit: Int = 0) -> String {
        var parts = message.text.isEmpty ? [] : [message.text]
        if let files = message.files, !files.isEmpty { parts.append(Attachments.prompt(files, limit: fileLimit)) }
        let descriptions = message.imageDescriptions ?? []
        parts += descriptions.enumerated().map { index, description in
            "[Attached image\(descriptions.count > 1 ? " \(index + 1)" : ""), as described by \(ImageSidecar.modelName), a vision model running alongside you: \(description)]"
        }
        return parts.joined(separator: "\n\n")
    }

    /// The characters of attached documents one message may give the model: a little over half the context, so
    /// the question, the conversation and the reply still fit.
    static var fileLimit: Int { Int(Double(contextTokens ?? 32_768) * 3.3 * 0.55) }

    /// Chat suits 64K of context; a model with less gets its largest preset.
    nonisolated static func context(_ model: LocalModel) -> String {
        model.contexts.contains("64k") ? "64k" : model.largestPreset
    }

    @discardableResult
    private func append(_ message: ChatMessage, to id: UUID) -> UUID? {
        guard let index = index(of: id) else { return nil }
        conversations[index].messages.append(message)
        return message.id
    }

    private func message(_ id: UUID, _ messageID: UUID) -> ChatMessage? {
        conversations.first { $0.id == id }?.messages.first { $0.id == messageID }
    }

    private func update(_ id: UUID, _ messageID: UUID, _ change: (inout ChatMessage) -> Void) {
        guard let index = index(of: id), let at = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { return }
        change(&conversations[index].messages[at])
    }

    // MARK: Tools

    /// Runs one tool call; true when it worked.
    @discardableResult
    private func run(_ call: ChatToolCall, in id: UUID, from messageID: UUID) async -> Bool {
        var worked = true
        let payload: String
        switch call.name {
        case "web_search":
            let query = call.argument("query") ?? ""
            update(id, messageID) { $0.steps.append(ChatStep(callID: call.id, kind: .search, subject: query)) }
            switch await WebSearch.search(query) {
            case .success(let results):
                payload = WebSearch.payload(results)
                step(id, messageID, call.id) { $0.results = results; $0.done = true }
            case .failure(let failure):
                payload = WebSearch.payload(failure)
                worked = false
                step(id, messageID, call.id) { $0.error = failure.message; $0.done = true }
            }
        case "image_search":
            let query = call.argument("query") ?? ""
            update(id, messageID) { $0.steps.append(ChatStep(callID: call.id, kind: .images, subject: query)) }
            switch await WebSearch.images(query) {
            case .success(let images):
                payload = WebSearch.payload(images)
                step(id, messageID, call.id) { $0.images = images; $0.done = true }
            case .failure(let failure):
                payload = WebSearch.payload(failure)
                worked = false
                step(id, messageID, call.id) { $0.error = failure.message; $0.done = true }
            }
        case "fetch_url":
            let address = call.argument("url") ?? ""
            update(id, messageID) { $0.steps.append(ChatStep(callID: call.id, kind: .read, subject: address)) }
            switch await WebSearch.fetch(address) {
            case .success(let page):
                payload = WebSearch.payload(page)
                step(id, messageID, call.id) { $0.done = true }
            case .failure(let failure):
                payload = WebSearch.payload(failure)
                worked = false
                step(id, messageID, call.id) { $0.error = failure.message; $0.done = true }
            }
        default:
            payload = WebSearch.payload(WebSearch.Failure(code: "unknown_tool", message: "There is no tool named \(call.name)."))
            update(id, messageID) { $0.steps.append(ChatStep(callID: call.id, kind: .other, subject: call.name, error: "Unknown tool", done: true)) }
        }
        var result = ChatMessage(role: .tool, text: payload)
        result.toolCallID = call.id
        append(result, to: id)
        save(id)
        return worked
    }

    private func step(_ id: UUID, _ messageID: UUID, _ callID: String, _ change: (inout ChatStep) -> Void) {
        update(id, messageID) { message in
            if let at = message.steps.firstIndex(where: { $0.callID == callID }) { change(&message.steps[at]) }
        }
    }

    // MARK: Streaming

    /// `finishing`: Search is on but this round offers no tools (the last round, or searching kept failing).
    private func systemPrompt(tools: Bool, finishing: Bool = false, searchFailed: Bool = false) -> String {
        let now = Self.today
        var prompt = "You are a helpful assistant running privately on the user’s Mac in Nearloop. It is \(now) (\(TimeZone.current.identifier)). Format answers in Markdown."
        if tools {
            prompt += """

            Web search is on. What you learned in training is out of date, and the world has changed since: news, versions, prices, people’s jobs, results, laws, products and figures may all be different now. So for any question that involves facts, search with web_search before you answer, even when you think you know; never present facts from memory as current. Answer without searching only when no facts are involved, such as writing, rewriting, math, or code the user gave you. Search with short keyword queries, search again if the results don’t settle it, and read the most relevant pages with fetch_url when snippets aren’t enough. If sources disagree, say so and prefer the most recent.

            Support every factual claim with its source: right after the claim, put a Markdown link to the page it came from, like ([Reuters](https://www.reuters.com/…)). Cite only URLs that came from your tool results, never invent one. Don’t add a separate list of sources at the end; Nearloop shows them under your answer.

            When a picture would help, such as what something looks like, a place, a product or a diagram, use image_search and put up to four of the most relevant images in your answer as Markdown images: ![short description](image_url), using image_url values exactly as image_search returned them.

            If a tool reports an error, tell the user what happened.
            """
        } else if finishing {
            prompt += searchFailed
                ? " Web search isn’t working right now (the searches above failed). Don’t try to search or call any tool: answer now from what you know and what any earlier results showed, and say clearly that you couldn’t check the web, so recent details may be out of date."
                : " You’ve searched enough: don’t search or call any tool again. Answer now with what you found, citing it, and say what you couldn’t confirm."
        } else {
            prompt += " You can’t search the web right now. When a question depends on recent facts, say that your information may be out of date and that turning on Search would let you check."
        }
        return prompt
    }

    private func requestMessages(_ conversation: Conversation, tools: Bool, thinks: Bool, finishing: Bool = false, searchFailed: Bool = false) -> [[String: Any]] {
        if finishing { return answerMessages(conversation, thinks: thinks, searchFailed: searchFailed) }  // fitted by the caller
        // A reply stopped between two tool calls has calls without results; the API needs each call answered,
        // so only the answered ones are sent.
        let answered = Set(conversation.messages.compactMap { $0.role == .tool ? $0.toolCallID : nil })
        var system = systemPrompt(tools: tools, finishing: finishing, searchFailed: searchFailed)
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for message in conversation.messages {
            switch message.role {
            case .user:
                let text = Self.textWithDescriptions(message, fileLimit: Self.fileLimit)
                if message.images.isEmpty || message.imageDescriptions != nil {
                    messages.append(["role": "user", "content": text])
                } else {
                    var parts: [[String: Any]] = message.images.map {
                        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\($0.base64EncodedString())"]]
                    }
                    if !text.isEmpty { parts.append(["type": "text", "text": text]) }
                    messages.append(["role": "user", "content": parts])
                }
            case .assistant:
                let calls = message.toolCalls.filter { answered.contains($0.id) }
                guard !message.text.isEmpty || !calls.isEmpty else { continue }
                var entry: [String: Any] = ["role": "assistant", "content": message.text]
                if !calls.isEmpty {
                    entry["tool_calls"] = calls.map {
                        ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]]
                    }
                }
                messages.append(entry)
            case .tool:
                messages.append(["role": "tool", "tool_call_id": message.toolCallID ?? "", "content": message.text])
            }
        }
        return messages
    }

    /// Streams one response from Kapitsa into the message; returns the tool calls it asked for.
    private func stream(_ id: UUID, into messageID: UUID, tools: Bool, finishing: Bool = false, searchFailed: Bool = false) async throws -> [ChatToolCall] {
        guard let conversation = conversations.first(where: { $0.id == id }) else { return [] }
        let choice = thinkingChoice
        let thinks = ChatThinking.thinks(choice, about: conversation.messages.last { $0.role == .user })
        // The whole request must fit the model's context with room left for the reply.
        let (fitted, shortened) = Self.fit(requestMessages(conversation, tools: tools, thinks: thinks, finishing: finishing, searchFailed: searchFailed),
                                           context: Self.contextTokens, tools: tools)
        if shortened {
            let size = Self.contextTokens.map { shortTokens($0) } ?? "its"
            update(id, messageID) { $0.contextNote = "Earlier parts of this chat were shortened to fit the model’s \(size)-token context." }
        }
        let server = ServerController.shared
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/v1/chat/completions")!, timeoutInterval: 900)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Nearloop/\(Updater.currentVersion)", forHTTPHeaderField: "User-Agent")
        if !server.apiKey.isEmpty { request.setValue("Bearer \(server.apiKey)", forHTTPHeaderField: "Authorization") }
        // Nearloop's own chats set their thinking themselves; Home's level is for the other apps.
        request.setValue("chat", forHTTPHeaderField: Gateway.ownThinkingHeader)
        var body: [String: Any] = [
            "model": server.record?.apiId ?? "local",
            "messages": fitted,
            "stream": true,
            "stream_options": ["include_usage": true],
        ]
        body.merge(ChatThinking.fields(choice, thinks: thinks)) { $1 }
        if tools { body["tools"] = WebSearch.tools }
        // The last round sends no tools: its request has no tool traffic left in it (see answerMessages).
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            var data = Data()
            for try await byte in bytes { data.append(byte); if data.count > 100_000 { break } }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = ((object?["error"] as? [String: Any])?["message"] as? String) ?? (object?["error"] as? String)
                ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw Kapitsa.Failure(errorDescription: "The model couldn’t answer: \(message.isEmpty ? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)" : message)")
        }

        let started = Date()
        var firstText: Date?, firstToken: Date?
        var finishReason: String?
        var text = "", reasoning = "", outputTokens: Int?
        var calls: [Int: ChatToolCall] = [:]
        var lastPush = Date.distantPast, lastSave = Date()
        func push(final: Bool) {
            guard final || Date().timeIntervalSince(lastPush) > 0.06 else { return }
            lastPush = Date()
            let (t, r) = (Self.withoutWrittenToolCalls(text), reasoning)
            update(id, messageID) { $0.text = t; $0.reasoning = r }
            // Every few seconds to disk, so a reply cut off by quitting or a crash keeps what was written.
            if Date().timeIntervalSince(lastSave) > 3 { lastSave = Date(); save(id) }
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if let usage = object["usage"] as? [String: Any] { outputTokens = usage["completion_tokens"] as? Int }
            if let error = object["error"] as? [String: Any] {
                throw Kapitsa.Failure(errorDescription: error["message"] as? String ?? "The model stopped with an error.")
            }
            guard let choice = (object["choices"] as? [[String: Any]])?.first else { continue }
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty { finishReason = reason }
            guard let delta = choice["delta"] as? [String: Any] else { continue }
            if let piece = delta["reasoning_content"] as? String, !piece.isEmpty {
                if firstToken == nil { firstToken = Date() }
                reasoning += piece
            }
            if let piece = delta["content"] as? String, !piece.isEmpty {
                if firstText == nil { firstText = Date() }
                if firstToken == nil { firstToken = Date() }
                text += piece
            }
            ChatToolCall.add((delta["tool_calls"] as? [[String: Any]]) ?? [], to: &calls)
            push(final: false)
        }
        push(final: true)
        let ordered = calls.keys.sorted().compactMap { calls[$0] }.map { call -> ChatToolCall in
            var call = call
            if call.id.isEmpty { call.id = "call_\(UUID().uuidString.prefix(12))" }
            return call
        }
        let ended = Date()
        update(id, messageID) { message in
            message.toolCalls = ordered
            if finishReason == "length" { message.cutOff = true }
            if ordered.isEmpty && message.text.isEmpty && message.error == nil {
                message.error = searchFailed ? "Web search isn’t working right now and the model didn’t write an answer. Try again, or turn Search off."
                                             : "The model didn’t write an answer. Try again."
            }
            if !message.reasoning.isEmpty { message.thinkingSeconds = (firstText ?? ended).timeIntervalSince(started) }
            if let outputTokens, outputTokens > 1 {
                message.outputTokens = outputTokens
                // Writing speed: from the first token, so reading the prompt doesn't count against it.
                let writing = ended.timeIntervalSince(firstToken ?? started)
                if writing > 0.2 { message.tokensPerSecond = Double(outputTokens - 1) / writing }
            }
        }
        return ordered
    }

    /// The final answer's request: the conversation in plain questions and answers, and this turn's tool
    /// results handed over as text with the question. After rounds of tool use a model tends to keep
    /// writing tool calls (Clover wrote one even with tool_choice "none"); with no tool markup left in what
    /// it reads, it answers.
    private func answerMessages(_ conversation: Conversation, thinks: Bool, searchFailed: Bool) -> [[String: Any]] {
        var system = "You are a helpful assistant running privately on the user’s Mac in Nearloop. It is \(Self.today) (\(TimeZone.current.identifier)). Format answers in Markdown."
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        let lastUser = conversation.messages.lastIndex { $0.role == .user } ?? conversation.messages.count
        // Earlier turns: what the user asked and what was answered, without the tool traffic.
        for message in conversation.messages[..<lastUser] {
            if message.role == .user {
                let text = Self.textWithDescriptions(message, fileLimit: Self.fileLimit)
                messages.append(["role": "user", "content": text.isEmpty ? "(an image)" : text])
            } else if message.role == .assistant, message.toolCalls.isEmpty, !message.text.isEmpty {
                messages.append(["role": "assistant", "content": message.text])
            }
        }
        // This turn's findings, from the tools' payloads.
        // Page text in proportion to the context: about a third of it, at most 24,000 characters.
        var lines: [String] = [], images: [String] = [], pageBudget = min(24_000, (Self.contextTokens ?? 72_000) * 6 / 5)
        for message in conversation.messages[lastUser...] where message.role == .tool {
            guard let payload = try? JSONSerialization.jsonObject(with: Data(message.text.utf8)) as? [String: Any], payload["ok"] as? Bool == true else { continue }
            for result in (payload["results"] as? [[String: Any]]) ?? [] {
                lines.append("- \(result["title"] as? String ?? "") (\(result["url"] as? String ?? "")): \(result["snippet"] as? String ?? "")")
            }
            if let content = payload["content"] as? String, let url = payload["url"] as? String, pageBudget > 0 {
                let excerpt = String(content.prefix(min(6_000, pageBudget)))
                pageBudget -= excerpt.count
                lines.append("\nPage \(url):\n\(excerpt)")
            }
            for image in ((payload["images"] as? [[String: Any]]) ?? []).prefix(6) {
                images.append("- \(image["title"] as? String ?? "") — image_url: \(image["image_url"] as? String ?? "") (page: \(image["page_url"] as? String ?? ""))")
            }
        }
        let question = conversation.messages.indices.contains(lastUser) ? conversation.messages[lastUser] : nil
        var ask = question.map { Self.textWithDescriptions($0, fileLimit: Self.fileLimit) } ?? ""
        if lines.isEmpty && images.isEmpty {
            ask += searchFailed
                ? "\n\n(Web search wasn’t working just now, so nothing could be checked online. Answer from what you know, and say clearly that recent details may be out of date.)"
                : "\n\n(Answer from what you know, and say what you couldn’t check online.)"
        } else {
            ask += "\n\nHere is what web searches and the pages read returned:\n\n" + lines.joined(separator: "\n")
            if !images.isEmpty { ask += "\n\nPictures found:\n" + images.joined(separator: "\n") }
            ask += "\n\nUsing this, answer the question above now. Cite each fact right after it with a Markdown link to its page, using only the URLs above. Don’t add a separate list of sources at the end. "
            if !images.isEmpty { ask += "If pictures help, include up to four as Markdown images: ![short description](image_url), with image_url exactly as listed. " }
            ask += "Say what these sources didn’t settle."
        }
        if let question, !question.images.isEmpty, question.imageDescriptions == nil {
            var parts: [[String: Any]] = question.images.map { ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\($0.base64EncodedString())"]] }
            parts.append(["type": "text", "text": ask])
            messages.append(["role": "user", "content": parts])
        } else {
            messages.append(["role": "user", "content": ask])
        }
        return messages
    }

    /// A model offered no tools sometimes writes a tool call as text (<tool_call>…</tool_call>, finished or
    /// not); that is never shown as an answer.
    nonisolated static func withoutWrittenToolCalls(_ text: String) -> String {
        guard text.contains("<tool_call") || text.contains("<function=") else { return text }
        return text.replacingOccurrences(of: #"(?s)<tool_call>.*?(</tool_call>|$)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?s)<function=[^>]*>.*?(</function>|$)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The date for the system prompt, without the time: Kapitsa reuses a conversation's cached prompt only
    /// while its beginning is unchanged, and a clock to the minute at the top rewrote it every minute, so each
    /// message made the model read the whole conversation again. The date changes once a day.
    static var today: String { Date().formatted(.dateTime.weekday(.wide).day().month(.wide).year()) }

    // MARK: Fitting the context

    /// The context one conversation can use on the running server: Kapitsa's own figure for a server this app
    /// loaded (what fits in memory, at most the context it was loaded with); nil for a server it didn't load.
    static var contextTokens: Int? {
        let server = ServerController.shared
        guard server.owned else { return nil }
        if let effective = server.stats.effectiveContext { return effective }
        guard let record = server.record else { return nil }
        return AppStore.shared.model(at: record.modelPath)?.contextTokens(record.context)
    }

    /// A rough token count: about 3.3 characters a token for English and code, an attached image about 1,300.
    nonisolated static func estimate(_ message: [String: Any]) -> Int {
        var characters = 0, images = 0
        if let text = message["content"] as? String { characters += text.count }
        for part in (message["content"] as? [[String: Any]]) ?? [] {
            if let text = part["text"] as? String { characters += text.count } else { images += 1 }
        }
        for call in (message["tool_calls"] as? [[String: Any]]) ?? [] {
            characters += ((call["function"] as? [String: Any])?["arguments"] as? String)?.count ?? 0
        }
        return characters * 10 / 33 + images * 1_300 + 8
    }

    /// Fits a request into `context` tokens, keeping room for the reply: first the search results and page
    /// text of earlier turns are shortened, then this turn's page text, then the oldest turns are left out.
    /// The system prompt and the latest question always stay. Returns the messages and whether any were cut.
    nonisolated static func fit(_ messages: [[String: Any]], context: Int?, tools: Bool) -> ([[String: Any]], Bool) {
        guard let context, messages.count > 1 else { return (messages, false) }
        let reserve = min(8_192, max(2_048, context / 4)), toolDefinitions = tools ? 700 : 0
        let budget = context - reserve - toolDefinitions
        var messages = messages
        var total: Int { messages.reduce(0) { $0 + estimate($1) } }
        guard total > budget else { return (messages, false) }
        let lastUser = messages.lastIndex { $0["role"] as? String == "user" } ?? messages.count - 1
        func shorten(_ index: Int, to characters: Int, label: String) {
            guard let text = messages[index]["content"] as? String, text.count > characters + 80 else { return }
            messages[index]["content"] = "[\(label), shortened to fit the context] " + text.prefix(characters) + " …"
        }
        // 1. Earlier turns' tool results (search results, page text): keep a short excerpt.
        for index in messages.indices where index < lastUser && messages[index]["role"] as? String == "tool" {
            shorten(index, to: 400, label: "Earlier tool result")
            if total <= budget { return (messages, true) }
        }
        // 2. This turn's tool results, the longest first, down to a few thousand characters each.
        let current = messages.indices.filter { $0 > lastUser && messages[$0]["role"] as? String == "tool" }
            .sorted { ((messages[$0]["content"] as? String)?.count ?? 0) > ((messages[$1]["content"] as? String)?.count ?? 0) }
        for limit in [6_000, 3_000, 1_200] {
            for index in current { shorten(index, to: limit, label: "Tool result"); if total <= budget { return (messages, true) } }
        }
        // 3. The oldest turns, a whole turn at a time so a tool call never loses its result.
        while total > budget {
            guard let start = messages.indices.first(where: { $0 > 0 && $0 < lastUserIndex(messages) }) else { break }
            let end = messages.indices.first { $0 > start && messages[$0]["role"] as? String == "user" } ?? messages.count
            guard end <= lastUserIndex(messages) else { break }
            messages.removeSubrange(start..<end)
        }
        return (messages, true)
    }

    nonisolated private static func lastUserIndex(_ messages: [[String: Any]]) -> Int {
        messages.lastIndex { $0["role"] as? String == "user" } ?? messages.count - 1
    }

    /// Picks up a reply that stopped at the end of the context.
    func continueReply(in id: UUID?) {
        guard !busy, let id = id ?? selectedID else { return }
        if let index = index(of: id) {
            conversations[index].messages.append(ChatMessage(role: .user, text: "Continue from where you stopped."))
            conversations[index].updated = Date()
        }
        reply(in: id, quick: id == quickID)
    }

    // MARK: Sources

    /// The pages behind a final answer, from the searches and reads that led to it (since the user's
    /// message): the ones the answer links to first, then pages read, then the top search results.
    static func sources(for message: ChatMessage, in conversation: Conversation) -> [WebSearch.Result] {
        guard message.role == .assistant, message.toolCalls.isEmpty, let end = conversation.messages.firstIndex(where: { $0.id == message.id }) else { return [] }
        let start = (conversation.messages[..<end].lastIndex { $0.role == .user } ?? -1) + 1
        let steps = conversation.messages[start...end].flatMap(\.steps)
        guard !steps.isEmpty else { return [] }
        let found = steps.flatMap(\.results)
        let read = steps.filter { $0.kind == .read && $0.error == nil }.map { step in
            found.first { $0.url == step.subject } ?? WebSearch.Result(title: URL(string: step.subject)?.host ?? step.subject, url: step.subject, snippet: "")
        }
        func key(_ url: String) -> String { url.lowercased().replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "www.", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        let text = message.text.lowercased()
        let cited = (read + found).filter { text.contains(key($0.url)) }
        var picked: [WebSearch.Result] = []
        for result in cited + read + found.prefix(3) where !picked.contains(where: { key($0.url) == key(result.url) }) {
            picked.append(result)
        }
        return Array(picked.prefix(8))
    }

    /// The pictures this conversation's image searches found, by address (each one and its preview). A picture in
    /// a reply loads by itself only when it is one of these: any other address is the model's own, and loading it
    /// would send whatever the model put in it to that site, which text it read (a page, a document) can ask for.
    nonisolated static func foundPictures(in conversation: Conversation) -> Set<String> {
        var found = Set<String>()
        for step in conversation.messages.lazy.flatMap(\.steps) {
            for image in step.images ?? [] { found.insert(image.image); found.insert(image.thumbnail) }
        }
        found.remove("")
        return found
    }

    // MARK: Images

    /// An image file as a JPEG no larger than 1600 pixels on its long side.
    nonisolated static func jpeg(from url: URL) -> Data? {
        guard let image = NSImage(contentsOf: url) else { return nil }
        return jpeg(from: image)
    }

    nonisolated static func jpeg(from image: NSImage) -> Data? {
        guard let rep = image.representations.first else { return nil }
        let width = CGFloat(rep.pixelsWide > 0 ? rep.pixelsWide : Int(image.size.width))
        let height = CGFloat(rep.pixelsHigh > 0 ? rep.pixelsHigh : Int(image.size.height))
        guard width > 0, height > 0 else { return nil }
        let scale = min(1, 1600 / max(width, height))
        let size = NSSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
