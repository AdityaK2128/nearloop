import Foundation

/// Mends the tool calls in one answer from the engine on its way to the app (`ToolRepair` does the mending of each),
/// for the three APIs agents use: OpenAI Chat Completions, Anthropic Messages and OpenAI Responses, streamed or not.
/// Everything but tool calls passes as it comes; a tool call is held until it is whole (Kapitsa sends each one whole
/// anyway), then sent on mended, against the tools the request offered. A call the model wrote into its text rather
/// than as a tool call ("<tool_call>{…}</tool_call>", or the XML form "<function=…>") becomes a real one when it
/// names an offered tool. An answer that isn't a 200, isn't JSON or an event stream, or can't be read passes unchanged.
final class ToolCallMender {
    enum API { case chat, messages, responses }

    /// What was seen and mended in one answer.
    struct Report: Equatable {
        var calls = 0
        /// Calls that needed mending, and were.
        var mended = 0
        /// Calls that couldn't be: a tool that wasn't offered, or arguments that can't be made into an object.
        var failed = 0
        var fixes: [ToolRepair.Fix: Int] = [:]
        /// The app or agent that asked, as its User-Agent names it (`SessionLog.product(ofUserAgent:)`).
        var agent = ""
    }

    let api: API
    let toolbox: ToolRepair.Toolbox
    private(set) var report = Report()
    /// Who asked, for the report.
    var agent: String {
        get { report.agent }
        set { report.agent = newValue }
    }

    static func api(for path: String) -> API? {
        switch path {
        case "/v1/chat/completions", "/chat/completions": return .chat
        case "/v1/messages", "/messages": return .messages
        case "/v1/responses", "/responses": return .responses
        default: return nil
        }
    }

    /// For a request to one of the three APIs that offers tools; nil for any other.
    init?(path: String, body: Data) {
        guard let api = Self.api(for: path), body.first == UInt8(ascii: "{"),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let toolbox = ToolRepair.Toolbox(request: object)
        guard !toolbox.isEmpty else { return nil }
        self.api = api
        self.toolbox = toolbox
    }

    init(api: API, toolbox: ToolRepair.Toolbox) {
        self.api = api
        self.toolbox = toolbox
    }

    // MARK: One call

    private struct Mended {
        var name: String
        /// Its arguments as JSON, or as they came when they can't be read.
        var text: String
        var readable: Bool
        var changed: Bool
    }

    /// Calls already mended, by their id, so one the Responses API repeats (when done, then in the finished response)
    /// reads the same and counts once.
    private var memo: [String: Mended] = [:]

    /// Mends one call's name and arguments. `arguments` is as the model sent it: text (where the API has a string of
    /// JSON, or Anthropic's streamed pieces put together), an object (Anthropic's input: `JSONFields`, which keep the
    /// model's order), or nothing. `wantsText` says which form the API has; `emptyIsFine` that no text at all means no
    /// arguments, as in Anthropic's stream.
    private func mend(key: String? = nil, name: String, arguments: Any?, wantsText: Bool, emptyIsFine: Bool = false,
                      written: Bool = false) -> Mended {
        if let key, let done = memo[key] { return done }
        var fixes = Set<ToolRepair.Fix>()
        if written { fixes.insert(.written) }
        var failed = false
        let tool = toolbox.name(for: name)
        if let tool, tool != name { fixes.insert(.name) }
        if tool == nil { failed = true }
        let schema = toolbox.schemas[tool ?? name]

        var object: JSONFields?
        switch arguments {
        case let text as String:
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                object = JSONFields()
                if !emptyIsFine { fixes.insert(wantsText ? .json : .shape) }
            } else if let (parsed, wasBroken) = ToolRepair.parseObject(text) {
                object = parsed
                if wasBroken { fixes.insert(.json) }
                if !wantsText { fixes.insert(.shape) }
            }
        case let given as JSONFields:
            object = given
            if wantsText { fixes.insert(.shape) }
        case let given as [String: Any]:
            object = JSONFields(given)
            if wantsText { fixes.insert(.shape) }
        case nil, is NSNull:
            object = JSONFields()
            fixes.insert(.shape)
        default:
            break
        }
        // A call written as text has no form of its own to be wrong in.
        if written { fixes.remove(.shape) }
        var result: Mended
        if var object {
            if written { object = ToolRepair.asText(object, schema: schema) }
            let (mended, more) = ToolRepair.mend(object: object, schema: schema)
            object = mended
            fixes.formUnion(more)
            let text = fixes.isEmpty ? (arguments as? String ?? object.text) : object.text
            result = Mended(name: tool ?? name, text: text, readable: true, changed: !fixes.isEmpty)
        } else {
            failed = true
            result = Mended(name: tool ?? name, text: arguments as? String ?? "", readable: false, changed: tool != nil && tool != name)
        }
        report.calls += 1
        if failed { report.failed += 1 }
        if !fixes.isEmpty {
            if !failed { report.mended += 1 }
            for fix in fixes { report.fixes[fix, default: 0] += 1 }
        }
        if let key { memo[key] = result }
        return result
    }

    // MARK: The HTTP answer

    private enum Stage { case head, pass, body, stream, done }
    private enum Framing { case length(Int), chunked, close }
    private enum ChunkState { case size, data, crlf, trailer }

    private var stage = Stage.head
    private var framing = Framing.close
    /// Bytes from the engine not yet handled.
    private var pending = Data()
    /// The engine's head as it sent it.
    private var head = Data()
    /// The head's lines but its length and transfer encoding, for an answer whose body changed.
    private var headLines: [String] = []
    /// An answer held whole: its body as it came, to pass on unchanged when nothing needed mending.
    private var raw = Data()
    /// The body without its chunked framing: the answer held whole, or the event text not yet a whole event.
    private var decoded = Data()
    private var chunkState = ChunkState.size
    private var chunkLeft = 0
    /// The most one answer held whole may be; a larger one passes unchanged.
    static let bodyLimit = 64 << 20

    private static let crlf = Data("\r\n".utf8)

    /// Takes the next bytes from the engine; returns what goes to the app now.
    func feed(_ data: Data) -> Data {
        if stage == .body { raw.append(data) }
        pending.append(data)
        var out = Data()
        process(into: &out, ended: false)
        return out
    }

    /// The engine has finished (or gone): returns the rest of the answer.
    func finish() -> Data {
        var out = Data()
        process(into: &out, ended: true)
        return out
    }

    private func process(into out: inout Data, ended: Bool) {
        switch stage {
        case .head:
            guard let end = pending.range(of: Data("\r\n\r\n".utf8)) else {
                if ended || pending.count > HTTPRequest.headLimit { passOn(&out) }
                return
            }
            head = pending[pending.startIndex..<end.upperBound]
            pending = Data(pending[end.upperBound...])
            readHead()
            switch stage {
            case .body: raw = pending
            case .pass, .stream: out.append(head)
            default: break
            }
            process(into: &out, ended: ended)
        case .pass:
            out.append(pending)
            pending.removeAll()
        case .done:
            pending.removeAll()
        case .body:
            var complete = false
            switch framing {
            case .length(let length):
                decoded.append(pending)
                pending.removeAll()
                complete = decoded.count >= length
                if complete { decoded = decoded.prefix(length) }
            case .chunked:
                guard let last = dechunk() else { return giveUp(&out) }
                complete = last
            case .close:
                decoded.append(pending)
                pending.removeAll()
                complete = ended
            }
            if decoded.count > Self.bodyLimit { return giveUp(&out) }
            guard complete else {
                if ended { giveUp(&out) }
                return
            }
            stage = .done
            if let body = mendBody(decoded) {
                out.append(Data((headLines + ["Content-Length: \(body.count)", "", ""]).joined(separator: "\r\n").utf8))
                out.append(body)
            } else {
                out.append(head)
                out.append(raw)
            }
        case .stream:
            var last = false
            if case .chunked = framing {
                guard let ended = dechunk() else {
                    // Not chunked as it said: the rest goes as it is.
                    stage = .pass
                    out.append(pending)
                    pending.removeAll()
                    return
                }
                last = ended
            } else {
                decoded.append(pending)
                pending.removeAll()
            }
            var text = Data()
            while let event = nextEvent() { text.append(transform(event)) }
            if last || ended {
                if !decoded.isEmpty {
                    text.append(transform(decoded))
                    decoded.removeAll()
                }
                text.append(endOfStream())
            }
            if case .chunked = framing {
                if !text.isEmpty { out.append(Self.chunk(text)) }
                if last {
                    out.append(Data("0\r\n\r\n".utf8))
                    stage = .done
                }
            } else {
                out.append(text)
            }
        }
    }

    /// Everything not yet sent goes as it came, and the rest of the answer too.
    private func passOn(_ out: inout Data) {
        out.append(pending)
        pending.removeAll()
        stage = .pass
    }

    /// An answer held whole that can't be read as one: it goes as it came.
    private func giveUp(_ out: inout Data) {
        out.append(head)
        out.append(raw)
        pending.removeAll()
        raw.removeAll()
        decoded.removeAll()
        stage = .pass
    }

    private func readHead() {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n").filter { !$0.isEmpty }
        func header(_ name: String) -> String? {
            lines.dropFirst().first { $0.lowercased().hasPrefix(name + ":") }
                .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
        }
        let status = lines.first?.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        let type = header("content-type")?.lowercased() ?? ""
        let chunked = header("transfer-encoding")?.lowercased().contains("chunked") == true
        let length = header("content-length").flatMap { Int($0) }
        let encoded = header("content-encoding").map { $0.lowercased() != "identity" } ?? false
        guard status == 200, !encoded else { stage = .pass; return }
        if type.contains("text/event-stream"), length == nil {
            stage = .stream
            framing = chunked ? .chunked : .close
        } else if type.contains("json") {
            stage = .body
            framing = chunked ? .chunked : length.map { .length($0) } ?? .close
            headLines = lines.filter { line in
                let name = line.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
                return name != "content-length" && name != "transfer-encoding"
            }
        } else {
            stage = .pass
        }
    }

    /// Moves the chunked body in `pending` to `decoded`; true once the last chunk came, nil when it isn't chunked.
    private func dechunk() -> Bool? {
        while true {
            switch chunkState {
            case .size:
                guard let end = pending.range(of: Self.crlf) else { return pending.count > 1024 ? nil : false }
                let line = String(decoding: pending[pending.startIndex..<end.lowerBound], as: UTF8.self)
                let digits = line.split(separator: ";", omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces) ?? ""
                guard let size = Int(digits, radix: 16), size >= 0 else { return nil }
                pending = Data(pending[end.upperBound...])
                if size == 0 { chunkState = .trailer } else { chunkLeft = size; chunkState = .data }
            case .data:
                guard !pending.isEmpty else { return false }
                let take = min(chunkLeft, pending.count)
                decoded.append(pending.prefix(take))
                pending = Data(pending.dropFirst(take))
                chunkLeft -= take
                if chunkLeft == 0 { chunkState = .crlf }
            case .crlf:
                guard pending.count >= 2 else { return false }
                pending = Data(pending.dropFirst(2))
                chunkState = .size
            case .trailer:
                guard let end = pending.range(of: Self.crlf) else { return false }
                let empty = end.lowerBound == pending.startIndex
                pending = Data(pending[end.upperBound...])
                if empty { return true }
            }
        }
    }

    private static func chunk(_ data: Data) -> Data {
        var out = Data((String(data.count, radix: 16) + "\r\n").utf8)
        out.append(data)
        out.append(crlf)
        return out
    }

    /// The next whole event in `decoded`, taken out of it, without the blank line that ends it.
    private func nextEvent() -> Data? {
        let lf = decoded.range(of: Data("\n\n".utf8)), crlf = decoded.range(of: Data("\r\n\r\n".utf8))
        guard let end = [lf, crlf].compactMap({ $0 }).min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let event = Data(decoded[decoded.startIndex..<end.lowerBound])
        decoded = Data(decoded[end.upperBound...])
        return event
    }

    // MARK: Events

    /// One event, as it goes on: unchanged, rewritten, held back, or with events put before it.
    private func transform(_ event: Data) -> Data {
        var unchanged = event
        unchanged.append(contentsOf: Array("\n\n".utf8))
        let text = String(decoding: event, as: UTF8.self)
        var name: String?, data: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = line.hasSuffix("\r") ? line.dropLast() : line
            if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                data.append(String(value))
            } else if line.hasPrefix("event:") {
                name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if !line.isEmpty {
                return unchanged  // an id, a retry or a comment: not one this changes
            }
        }
        guard !data.isEmpty else { return unchanged }
        let payload = data.joined(separator: "\n")
        if payload == "[DONE]" { return encode(endOfStreamEvents(), named: false) + unchanged }
        guard let object = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let events = handle(object, written: payload) else { return unchanged }
        return encode(events, named: name != nil)
    }

    private func encode(_ events: [[String: Any]], named: Bool) -> Data {
        var out = Data()
        for event in events {
            guard let json = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes]) else { continue }
            if named, let type = event["type"] as? String { out.append(Data("event: \(type)\n".utf8)) }
            out.append(Data("data: ".utf8))
            out.append(json)
            out.append(Data("\n\n".utf8))
        }
        return out
    }

    /// The events one event becomes; nil when it goes unchanged. `written` is the event's own text.
    private func handle(_ event: [String: Any], written: String) -> [[String: Any]]? {
        switch api {
        case .chat: return chatEvent(event)
        case .messages: return messagesEvent(event, written: written)
        case .responses: return responsesEvent(event)
        }
    }

    /// What is still held when the stream ends: calls never closed, text that might have begun a written call.
    private func endOfStream() -> Data {
        encode(endOfStreamEvents(), named: api != .chat)
    }

    private func endOfStreamEvents() -> [[String: Any]] {
        guard api == .chat else { return [] }
        var events: [[String: Any]] = []
        for choice in Set(heldCalls.keys).union(written.keys).sorted() {
            let (calls, text) = closeChoice(choice)
            if !text.isEmpty { events.append(chatChunk(choice: choice, delta: ["content": text])) }
            if let calls { events.append(calls) }
        }
        return events
    }

    // MARK: Chat Completions

    private struct HeldCall {
        var id: String?
        var name = ""
        var arguments = ""
        var object: JSONFields?
        var written = false
    }

    /// Tool calls being held, by choice and by their index in it.
    private var heldCalls: [Int: [Int: HeldCall]] = [:]
    /// Text being watched for calls written into it, by choice.
    private var written: [Int: WrittenCalls] = [:]
    /// The id, model and time of the stream's chunks, for the ones made here.
    private var template: [String: Any] = [:]

    private func chatEvent(_ chunk: [String: Any]) -> [[String: Any]]? {
        template = chunk.filter { ["id", "object", "created", "model", "system_fingerprint"].contains($0.key) }
        guard var choices = chunk["choices"] as? [[String: Any]], !choices.isEmpty else { return nil }
        var changed = false, before: [[String: Any]] = []
        for (position, var choice) in choices.enumerated() {
            let index = choice["index"] as? Int ?? position
            if var delta = choice["delta"] as? [String: Any] {
                if let pieces = delta["tool_calls"] as? [[String: Any]] {
                    hold(pieces, choice: index)
                    delta["tool_calls"] = nil
                    changed = true
                }
                if let text = delta["content"] as? String, !text.isEmpty {
                    var watch = written[index] ?? watcher()
                    if watch.mayHold(text) {
                        let (passed, calls) = watch.take(text)
                        for call in calls { holdWritten(call, choice: index) }
                        if passed != text || !calls.isEmpty {
                            delta["content"] = passed
                            changed = true
                        }
                    }
                    written[index] = watch.idle ? nil : watch
                }
                choice["delta"] = delta
            }
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty,
               heldCalls[index] != nil || written[index] != nil {
                let (calls, text) = closeChoice(index)
                if var delta = choice["delta"] as? [String: Any], !text.isEmpty {
                    delta["content"] = (delta["content"] as? String ?? "") + text
                    choice["delta"] = delta
                }
                if let calls {
                    before.append(calls)
                    if reason == "stop" { choice["finish_reason"] = "tool_calls" }
                }
                changed = true
            }
            choices[position] = choice
        }
        guard changed else { return nil }
        var rewritten = chunk
        rewritten["choices"] = choices
        let empty = choices.allSatisfy { choice in
            let delta = choice["delta"] as? [String: Any] ?? [:]
            let content = delta["content"] as? String
            return delta.count == (content != nil ? 1 : 0) && (content ?? "").isEmpty
                && !(choice["finish_reason"] is String) && choice["logprobs"].map({ $0 is NSNull }) ?? true
        } && (chunk["usage"].map { $0 is NSNull } ?? true)
        return before + (empty ? [] : [rewritten])
    }

    /// A watch for calls written into text, which knows the tools offered.
    private func watcher() -> WrittenCalls {
        var watch = WrittenCalls()
        let toolbox = toolbox
        watch.known = { toolbox.name(for: $0) != nil }
        return watch
    }

    private func hold(_ pieces: [[String: Any]], choice: Int) {
        var calls = heldCalls[choice] ?? [:]
        for piece in pieces {
            let index = piece["index"] as? Int ?? calls.count
            var call = calls[index] ?? HeldCall()
            if let id = piece["id"] as? String, !id.isEmpty { call.id = id }
            let function = piece["function"] as? [String: Any] ?? [:]
            if let name = function["name"] as? String { call.name += name }
            if let text = function["arguments"] as? String { call.arguments += text }
            if let object = function["arguments"] as? [String: Any] { call.object = JSONFields(object) }
            calls[index] = call
        }
        heldCalls[choice] = calls
    }

    private func holdWritten(_ call: WrittenCalls.Call, choice: Int) {
        var calls = heldCalls[choice] ?? [:]
        let index = (calls.keys.max() ?? -1) + 1
        var held = HeldCall(name: call.name, written: true)
        if let text = call.arguments as? String { held.arguments = text } else { held.object = call.arguments as? JSONFields ?? JSONFields() }
        calls[index] = held
        heldCalls[choice] = calls
    }

    /// A choice has ended: its calls, mended, as one chunk (nil when none), and the text held back that wasn't one.
    private func closeChoice(_ choice: Int) -> (calls: [String: Any]?, text: String) {
        var text = ""
        if var watch = written.removeValue(forKey: choice) {
            let (rest, calls) = watch.close()
            text = rest
            for call in calls { holdWritten(call, choice: choice) }
        }
        guard let calls = heldCalls.removeValue(forKey: choice), !calls.isEmpty else { return (nil, text) }
        let mended = calls.keys.sorted().map { index -> [String: Any] in
            let call = calls[index]!
            let result = mend(name: call.name, arguments: call.object ?? call.arguments, wantsText: true, written: call.written)
            return ["index": index, "id": call.id ?? "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased(),
                    "type": "function", "function": ["name": result.name, "arguments": result.text]]
        }
        return (chatChunk(choice: choice, delta: ["tool_calls": mended]), text)
    }

    private func chatChunk(choice: Int, delta: [String: Any]) -> [String: Any] {
        var chunk = template
        if chunk["object"] == nil { chunk["object"] = "chat.completion.chunk" }
        chunk["choices"] = [["index": choice, "delta": delta, "finish_reason": NSNull()]]
        return chunk
    }

    // MARK: Anthropic Messages

    /// Tool-use blocks being held, by block index: the tool's name and the input's pieces.
    private var blocks: [Int: (name: String, json: String)] = [:]

    private func messagesEvent(_ event: [String: Any], written: String) -> [[String: Any]]? {
        let index = event["index"] as? Int ?? -1
        switch event["type"] as? String {
        case "content_block_start":
            guard var block = event["content_block"] as? [String: Any], block["type"] as? String == "tool_use",
                  let name = block["name"] as? String else { return nil }
            var json = ""
            if let input = JSONFields(Data(written.utf8))?["content_block"]?.fields?["input"]?.fields, !input.isEmpty { json = input.text }
            blocks[index] = (name, json)
            let tool = toolbox.name(for: name) ?? name
            guard tool != name || !json.isEmpty else { return nil }
            block["name"] = tool
            block["input"] = [String: Any]()
            var copy = event
            copy["content_block"] = block
            return [copy]
        case "content_block_delta":
            guard blocks[index] != nil, let delta = event["delta"] as? [String: Any],
                  delta["type"] as? String == "input_json_delta" else { return nil }
            blocks[index]!.json += delta["partial_json"] as? String ?? ""
            return []
        case "content_block_stop":
            guard let block = blocks.removeValue(forKey: index) else { return nil }
            let result = mend(name: block.name, arguments: block.json, wantsText: true, emptyIsFine: true)
            let text = result.changed ? result.text : block.json
            guard !text.isEmpty else { return [event] }
            let delta: [String: Any] = ["type": "content_block_delta", "index": index,
                                        "delta": ["type": "input_json_delta", "partial_json": text]]
            return [delta, event]
        default:
            return nil
        }
    }

    // MARK: Responses

    /// Function-call items being streamed, by item id: the tool's name and the arguments' pieces.
    private var items: [String: (name: String, arguments: String)] = [:]

    private func responsesEvent(_ event: [String: Any]) -> [[String: Any]]? {
        let id = event["item_id"] as? String ?? ""
        switch event["type"] as? String {
        case "response.output_item.added":
            guard var item = event["item"] as? [String: Any], item["type"] as? String == "function_call",
                  let key = item["id"] as? String ?? item["call_id"] as? String, let name = item["name"] as? String else { return nil }
            items[key] = (name, "")
            guard let tool = toolbox.name(for: name), tool != name else { return nil }
            item["name"] = tool
            var copy = event
            copy["item"] = item
            return [copy]
        case "response.function_call_arguments.delta":
            guard items[id] != nil else { return nil }
            items[id]!.arguments += event["delta"] as? String ?? ""
            return []
        case "response.function_call_arguments.done":
            guard let held = items[id] else { return nil }
            let result = mend(key: id, name: event["name"] as? String ?? held.name,
                              arguments: event["arguments"] as? String ?? held.arguments, wantsText: true)
            var delta: [String: Any] = ["type": "response.function_call_arguments.delta", "item_id": id, "delta": result.text]
            if let position = event["output_index"] { delta["output_index"] = position }
            var copy = event
            copy["arguments"] = result.text
            if event["name"] != nil { copy["name"] = result.name }
            return [delta, copy]
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any], let mended = responsesItem(item) else { return nil }
            var copy = event
            copy["item"] = mended
            return [copy]
        case "response.completed", "response.incomplete":
            guard let response = event["response"] as? [String: Any], let mended = responsesOutput(response) else { return nil }
            var copy = event
            copy["response"] = mended
            return [copy]
        default:
            return nil
        }
    }

    private func responsesItem(_ item: [String: Any]) -> [String: Any]? {
        guard item["type"] as? String == "function_call", let name = item["name"] as? String else { return nil }
        let key = item["id"] as? String ?? item["call_id"] as? String
        let result = mend(key: key, name: name, arguments: item["arguments"], wantsText: true)
        guard result.changed || result.name != name else { return nil }
        var copy = item
        copy["name"] = result.name
        copy["arguments"] = result.text
        return copy
    }

    private func responsesOutput(_ response: [String: Any]) -> [String: Any]? {
        guard var output = response["output"] as? [[String: Any]] else { return nil }
        var changed = false
        for (index, item) in output.enumerated() {
            if let mended = responsesItem(item) { output[index] = mended; changed = true }
        }
        guard changed else { return nil }
        var copy = response
        copy["output"] = output
        return copy
    }

    // MARK: Whole answers

    /// A whole answer's body (not streamed) with its calls mended; nil when nothing changed or it can't be read.
    func mendWhole(_ body: Data) -> Data? { mendBody(body) }

    /// The answer's body with its calls mended; nil when nothing changed or it can't be read.
    private func mendBody(_ body: Data) -> Data? {
        guard var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        var changed = false
        switch api {
        case .chat:
            guard var choices = object["choices"] as? [[String: Any]] else { return nil }
            for (position, var choice) in choices.enumerated() {
                guard var message = choice["message"] as? [String: Any] else { continue }
                var calls = message["tool_calls"] as? [[String: Any]] ?? []
                for (index, var call) in calls.enumerated() {
                    guard var function = call["function"] as? [String: Any], let name = function["name"] as? String else { continue }
                    let result = mend(name: name, arguments: function["arguments"], wantsText: true)
                    guard result.changed || result.name != name else { continue }
                    function["name"] = result.name
                    function["arguments"] = result.text
                    call["function"] = function
                    calls[index] = call
                    changed = true
                }
                if let text = message["content"] as? String {
                    var watch = watcher()
                    if watch.mayHold(text) {
                        var (passed, found) = watch.take(text)
                        let (rest, more) = watch.close()
                        passed += rest
                        found += more
                        if !found.isEmpty {
                            for call in found {
                                let result = mend(name: call.name, arguments: call.arguments, wantsText: true, written: true)
                                calls.append(["id": "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24).lowercased(),
                                              "type": "function", "function": ["name": result.name, "arguments": result.text]])
                            }
                            let trimmed = passed.trimmingCharacters(in: .whitespacesAndNewlines)
                            message["content"] = trimmed.isEmpty ? NSNull() : passed
                            if choice["finish_reason"] as? String == "stop" { choice["finish_reason"] = "tool_calls" }
                            changed = true
                        }
                    }
                }
                if !calls.isEmpty { message["tool_calls"] = calls }
                choice["message"] = message
                choices[position] = choice
            }
            object["choices"] = choices
        case .messages:
            return mendMessage(body)
        case .responses:
            guard let mended = responsesOutput(object) else { return nil }
            object = mended
            changed = true
        }
        guard changed else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    /// Anthropic's whole answer, changed in its own text: a call's input is an object in it, which the agent keeps in
    /// the order it comes in.
    private func mendMessage(_ body: Data) -> Data? {
        guard var message = JSONFields(body), var content = message["content"]?.items else { return nil }
        var changed = false
        for (index, item) in content.enumerated() {
            guard var block = item.fields, block["type"]?.string == "tool_use", let name = block["name"]?.string else { continue }
            let input = block["input"]
            let arguments: Any? = if let fields = input?.fields { fields } else { input?.value }
            let result = mend(name: name, arguments: arguments, wantsText: false)
            guard result.changed || result.name != name, result.readable else { continue }
            block["name"] = JSONText(result.name)
            block["input"] = JSONText(written: Data(result.text.utf8))
            content[index] = block.json
            changed = true
        }
        guard changed else { return nil }
        message["content"] = JSONText(content)
        return message.data
    }
}

/// Watches a model's text for tool calls it wrote into it rather than as calls: "<tool_call>{…}</tool_call>" (JSON,
/// or the XML form inside), "<function=name><parameter=key>value</parameter></function>", and the other ways models
/// fall back to when they lose their own format, as Qwen 4 does on follow-up calls: "<function_calls><invoke
/// name=…><parameter name=…>", "<function name=…>", a tag named after the tool, "name>{json}", or
/// "<function_name>…<parameters>{json}". Text that can't be the start of one passes at once; text that might be is
/// held until it is known. Calls become calls only when every one names a tool the request offered (`known`);
/// anything else goes on as text, as it was written.
struct WrittenCalls {
    struct Call {
        var name: String
        /// An object (`JSONFields`, in the order the model wrote it), or text to be read as one.
        var arguments: Any
    }

    /// Where a written call starts, and the ways it can end. A model that lost its format often ends a
    /// "<tool_call>" with "</function_calls>" and never closes the tool call itself.
    private static let markers: [(open: String, closes: [String])] = [
        ("<tool_call>", ["</tool_call>", "</function_calls>", "</function_results>"]),
        ("<function=", ["</function>"]),
        ("<function_calls>", ["</function_calls>"]),
    ]
    private var held = ""
    private var closing: [String]?
    /// A "</tool_call>" that may still follow a call that ended another way, dropped rather than shown.
    private var stray: String?
    var known: (String) -> Bool = { _ in true }

    /// Nothing held: text with no "<" in it can go on untouched.
    var idle: Bool { held.isEmpty && closing == nil && stray == nil }

    /// Whether this text needs watching: it, or what is held, could hold a call.
    func mayHold(_ text: String) -> Bool { !held.isEmpty || stray != nil || text.contains("<") }

    /// Takes the next text: what can go on now, and the calls it finished.
    mutating func take(_ text: String) -> (text: String, calls: [Call]) {
        held += text
        var out = "", calls: [Call] = []
        while true {
            if let stray {
                let rest = held.drop { $0.isWhitespace }
                if rest.hasPrefix(stray) {
                    held = String(rest.dropFirst(stray.count))
                    self.stray = nil
                    continue
                }
                if stray.hasPrefix(rest) { break }  // still arriving, or nothing yet
                self.stray = nil
            }
            if let closing {
                guard let end = closing.compactMap({ held.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else { break }
                let block = String(held[..<end.upperBound])
                held = String(held[end.upperBound...])
                self.closing = nil
                if block.hasPrefix("<tool_call>"), !block.hasSuffix("</tool_call>") { stray = "</tool_call>" }
                let found = Self.calls(in: block)
                if !found.isEmpty, found.allSatisfy({ known($0.name) }) { calls += found } else { out += block; stray = nil }
                continue
            }
            let starts = Self.markers.compactMap { marker in held.range(of: marker.open).map { ($0, marker.closes) } }
            if let (start, closes) = starts.min(by: { $0.0.lowerBound < $1.0.lowerBound }) {
                out += held[..<start.lowerBound]
                held = String(held[start.lowerBound...])
                self.closing = closes
                continue
            }
            // Keep only an ending that could still become a marker.
            let keep = Self.markers.map { marker in
                (1..<marker.open.count).reversed().first { held.hasSuffix(marker.open.prefix($0)) } ?? 0
            }.max() ?? 0
            out += held.dropLast(keep)
            held = String(held.suffix(keep))
            break
        }
        return (out, calls)
    }

    /// The text has ended: a call left open is read as it is; what can't be one goes on as text.
    mutating func close() -> (text: String, calls: [Call]) {
        defer { held = ""; closing = nil; stray = nil }
        if closing != nil {
            let found = Self.calls(in: held)
            if !found.isEmpty, found.allSatisfy({ known($0.name) }) { return ("", found) }
        }
        return (stray != nil && held.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : held, [])
    }

    /// The first call a block of text holds.
    static func read(_ block: String) -> Call? { calls(in: block).first }

    /// The calls a block of text holds, in whichever of the written forms it uses; none when it isn't one.
    static func calls(in block: String) -> [Call] {
        var inner = block.trimmingCharacters(in: .whitespacesAndNewlines)
        if inner.hasPrefix("<tool_call>") { inner.removeFirst("<tool_call>".count) }
        if inner.hasSuffix("</tool_call>") { inner.removeLast("</tool_call>".count) }
        inner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        // The wrapper of the fallback forms, with or without its "<".
        for wrapper in ["function_calls", "function_results"] {
            for open in ["<\(wrapper)>", "\(wrapper)>"] where inner.hasPrefix(open) {
                inner.removeFirst(open.count)
                if let close = inner.range(of: "</\(wrapper)>", options: .backwards) { inner = String(inner[..<close.lowerBound]) }
                inner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if inner.hasPrefix("function=") { inner = "<" + inner }  // the "<" lost
        if inner.hasPrefix("<function=") { return xml(inner).map { [$0] } ?? [] }
        if inner.contains("<invoke") { return invokes(inner) }
        if let call = named(inner) { return [call] }
        if let call = nameAndParameters(inner) { return [call] }
        if let (object, _) = ToolRepair.parseObject(inner),
           let name = (object["name"] ?? object["function"] ?? object["tool"])?.string, !name.isEmpty {
            let arguments = object["arguments"] ?? object["parameters"] ?? object["input"]
            if let text = arguments?.string { return [Call(name: name, arguments: text)] }
            return [Call(name: name, arguments: arguments?.fields ?? JSONFields())]
        }
        if let call = nameThenJSON(inner) { return [call] }
        if let call = toolTag(inner) { return [call] }
        return []
    }

    /// "<function=name>" then "<parameter=key>value</parameter>" for each argument; a value that reads as JSON (a
    /// number, a list) is taken as that, anything else as text.
    static func xml(_ text: String) -> Call? {
        guard let open = text.range(of: "<function="), let end = text[open.upperBound...].firstIndex(of: ">") else { return nil }
        let name = text[open.upperBound..<end].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        var arguments = JSONFields()
        var rest = text[text.index(after: end)...]
        while let start = rest.range(of: "<parameter=") {
            guard let close = rest[start.upperBound...].firstIndex(of: ">") else { break }
            let key = rest[start.upperBound..<close].trimmingCharacters(in: .whitespaces)
            let after = rest[rest.index(after: close)...]
            let stop = after.range(of: "</parameter>")
            arguments[key] = value(String(after[..<(stop?.lowerBound ?? after.endIndex)]))
            rest = stop.map { after[$0.upperBound...] } ?? after[after.endIndex...]
        }
        return Call(name: name, arguments: arguments)
    }

    /// A value as written: JSON when it is JSON other than a string (a number, a list), else the text.
    static func value(_ text: String) -> JSONText {
        var text = text
        if text.hasPrefix("\n") { text.removeFirst() }
        if text.hasSuffix("\n") { text.removeLast() }
        if let json = ToolRepair.json(text), json.string == nil, json.text == text { return json }
        return JSONText(text)
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        }
    }

    /// The arguments inside a call: "<parameter=key>v</parameter>", "<parameter name="key">v</parameter>", or, when
    /// there are none of those, "<key>v</key>" for each.
    static func parameters(_ text: String) -> JSONFields {
        var arguments = JSONFields()
        for m in matches(#"<parameter\s*=\s*["']?([^"'>\s]+)["']?\s*>(.*?)</parameter>"#, in: text) { arguments[m[1]] = value(m[2]) }
        for m in matches(#"<parameter\s+name\s*=\s*["']([^"']+)["']\s*>(.*?)</parameter>"#, in: text) { arguments[m[1]] = value(m[2]) }
        if arguments.isEmpty {
            for m in matches(#"<([A-Za-z_][\w.-]*)>(.*?)</\1>"#, in: text) { arguments[m[1]] = value(m[2]) }
        }
        return arguments
    }

    /// "<invoke name="tool">…</invoke>", one or more.
    static func invokes(_ text: String) -> [Call] {
        matches(#"<invoke\s+name\s*=\s*["']([^"']+)["']\s*>(.*?)(?:</invoke>|$)"#, in: text).map {
            Call(name: $0[1].trimmingCharacters(in: .whitespaces), arguments: parameters($0[2]))
        }
    }

    /// "<function name="tool">…</function>".
    static func named(_ text: String) -> Call? {
        guard let m = matches(#"^<function\s+name\s*=\s*["']([^"']+)["']\s*>(.*?)(?:</function>|$)"#, in: text).first else { return nil }
        return Call(name: m[1].trimmingCharacters(in: .whitespaces), arguments: parameters(m[2]))
    }

    /// "<function_name>tool</function_name><parameters>{json}</parameters>" (or "<arguments>").
    static func nameAndParameters(_ text: String) -> Call? {
        guard let m = matches(#"^<(?:function_name|name|tool_name)>\s*([^<]+?)\s*</(?:function_name|name|tool_name)>(.*)$"#, in: text).first else { return nil }
        let body = matches(#"<(parameters|arguments|input)>(.*?)</\1>"#, in: m[2]).first?[2] ?? ""
        let arguments: Any = ToolRepair.parseObject(body)?.0 ?? (body.isEmpty ? JSONFields() : body)
        return Call(name: m[1], arguments: arguments)
    }

    /// "tool>{json}": the name, then its arguments as JSON.
    static func nameThenJSON(_ text: String) -> Call? {
        guard let m = matches(#"^([A-Za-z_][\w.-]*)\s*>\s*(\{.*)$"#, in: text).first, let (object, _) = ToolRepair.parseObject(m[2]) else { return nil }
        return Call(name: m[1], arguments: object)
    }

    /// "<tool>…</tool>": a tag named after the tool, its arguments inside.
    static func toolTag(_ text: String) -> Call? {
        guard let m = matches(#"^<([A-Za-z_][\w.-]*)>(.*?)(?:</\1>|$)"#, in: text).first else { return nil }
        let inside = m[2].trimmingCharacters(in: .whitespacesAndNewlines)
        if let (object, _) = ToolRepair.parseObject(inside) { return Call(name: m[1], arguments: object) }
        return Call(name: m[1], arguments: parameters(inside))
    }
}

