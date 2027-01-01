import Foundation

/// How a model's thinking can be set, as its own files say (`EngineDriver.thinking`).
struct ThinkingOptions: Equatable {
    /// The efforts the model renders differently, lowest first ("low", "high", "xhigh"); empty for a model whose
    /// thinking only turns on and off.
    let levels: [String]
}

/// The thinking level Home sets for a model, which Nearloop gives the requests of coding agents and other apps on
/// their way to the engine (`HTTPRequest.setThinking`), whatever the app asked: "auto" leaves each app's own, "none"
/// turns thinking off, and an effort name sets that effort. Nearloop's own chats set theirs (`ChatThinking`).
enum Thinking {
    static let auto = "auto"
    static let off = "none"
    /// The effort a model that only turns thinking on and off gets for On: both engines read it as on, at the
    /// template's default.
    static let on = "high"

    private static let lock = NSLock()
    private static var known: [String: ThinkingOptions?] = [:]

    /// What the model's engine says of its thinking, read once per model.
    static func options(for model: LocalModel) -> ThinkingOptions? {
        lock.lock()
        if let cached = known[model.path] { lock.unlock(); return cached }
        lock.unlock()
        let options = model.engine.driver.thinking(of: model)
        lock.lock(); known[model.path] = options; lock.unlock()
        return options
    }

    /// The choices Home offers for a model, in order.
    static func choices(_ options: ThinkingOptions) -> [String] {
        [auto, off] + (options.levels.isEmpty ? [on] : options.levels)
    }

    static func label(_ level: String, _ options: ThinkingOptions) -> String {
        switch level {
        case auto: return "Agent Thinking: App Decides"
        case off: return "Agent Thinking: Off"
        default:
            if options.levels.isEmpty { return "Agent Thinking: On" }
            let names = ["minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra High", "max": "Max"]
            return "Agent Thinking: " + (names[level] ?? level.capitalized)
        }
    }

    /// The level set for a model, if Home sets one and the model still offers it.
    static func level(for model: LocalModel) -> String? {
        guard let options = options(for: model) else { return nil }
        let level = Prefs.thinking(for: model)
        return level != auto && choices(options).contains(level) ? level : nil
    }
}

extension HTTPRequest {
    /// The requests whose thinking Nearloop sets: OpenAI's Chat Completions and Responses, Anthropic's Messages, and
    /// Ollama's chat and generate.
    static let thinkingPaths: Set<String> = ["/v1/chat/completions", "/v1/responses", "/v1/messages", "/api/chat", "/api/generate"]

    /// Sets the request's thinking to `level` in the fields its API has for it, replacing what the app sent, as
    /// Kapitsa and Splash both read them. Everything else stays as the app wrote it: the model reads the tools in it.
    mutating func setThinking(_ level: String, path: String) {
        guard Self.thinkingPaths.contains(path), var request = JSONFields(body) else { return }
        let off = level == Thinking.off
        switch path {
        case "/v1/chat/completions":
            // reasoning_effort alone decides: a template switch the app sent would outrank it.
            request["reasoning_effort"] = JSONText(level)
            request["enable_thinking"] = nil
            if var kwargs = request["chat_template_kwargs"]?.fields {
                kwargs["enable_thinking"] = nil
                kwargs["reasoning_effort"] = nil
                request["chat_template_kwargs"] = kwargs.json
            }
        case "/v1/responses":
            var reasoning = request["reasoning"]?.fields ?? JSONFields()
            reasoning["effort"] = JSONText(level)
            request["reasoning"] = reasoning.json
        case "/v1/messages":
            if off {
                request["thinking"] = ["type": "disabled"]
            } else {
                // An app's own budget stays; thinking it left off comes on, adaptive, which needs no budget.
                let type = request["thinking"]?.fields?["type"]?.string
                if type != "enabled" && type != "adaptive" { request["thinking"] = ["type": "adaptive"] }
                var config = request["output_config"]?.fields ?? JSONFields()
                // Messages' efforts start at low.
                config["effort"] = level == "minimal" ? "low" : JSONText(level)
                request["output_config"] = config.json
            }
        default:  // Ollama: think is on, off, or a level its templates read
            request["think"] = off ? false : (["low", "medium"].contains(level) ? JSONText(level) : true)
        }
        body = request.data
    }
}
