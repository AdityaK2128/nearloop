import Foundation

/// Tool calls as small local models sometimes write them: arguments that aren't quite JSON (text after the object,
/// code fences, a missing closing bracket, trailing commas, Python's True and None, single quotes), an argument the
/// tool takes as an object or a list sent as a string holding one, numbers and booleans in quotes, the whole call
/// wrapped inside its arguments, or the tool's name spelled differently. An agent given such a call usually fails
/// it, retries, or stops. Nearloop mends these on their way from the engine (`ToolCallMender`), against the tools
/// the request offered, and counts what it mended for each model.
enum ToolRepair {
    /// What was mended in a call.
    enum Fix: String, Codable, CaseIterable {
        /// The arguments weren't valid JSON.
        case json
        /// An object or a list argument came as a string holding it.
        case nested
        /// A number or a boolean came in quotes.
        case quoted
        /// The call came wrapped inside its own arguments ({"name": …, "arguments": {…}}).
        case wrapped
        /// The tool's name didn't match the one offered (case, separators, a "functions." prefix).
        case name
        /// The arguments came as an object where the API has a string of JSON, or the other way round.
        case shape
        /// The call was written into the model's text rather than made as a call.
        case written

        var label: String {
            switch self {
            case .json: return "invalid JSON"
            case .nested: return "objects sent as text"
            case .quoted: return "quoted numbers or booleans"
            case .wrapped: return "calls wrapped in their arguments"
            case .name: return "misspelled tool names"
            case .shape: return "arguments in the wrong form"
            case .written: return "calls written as text"
            }
        }
    }

    /// The tools a request offered, by name, with the JSON Schema of each one's arguments.
    struct Toolbox {
        let schemas: [String: [String: Any]]
        var isEmpty: Bool { schemas.isEmpty }

        /// From a request body: OpenAI Chat Completions ({type, function: {name, parameters}}), Responses ({type,
        /// name, parameters}) or Anthropic Messages ({name, input_schema}).
        init(request body: [String: Any]) {
            var schemas: [String: [String: Any]] = [:]
            for tool in body["tools"] as? [[String: Any]] ?? [] {
                let function = tool["function"] as? [String: Any] ?? tool
                guard let name = function["name"] as? String, !name.isEmpty else { continue }
                schemas[name] = (function["parameters"] ?? function["input_schema"]) as? [String: Any] ?? [:]
            }
            self.schemas = schemas
        }

        init(schemas: [String: [String: Any]]) { self.schemas = schemas }

        /// The offered tool a call's name means: itself, else the one it differs from only in case, separators or a
        /// "functions." prefix; nil when none.
        func name(for called: String) -> String? {
            if schemas[called] != nil { return called }
            func plain(_ name: String) -> String {
                var name = name.lowercased()
                for prefix in ["functions.", "function.", "tools.", "tool."] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
                return name.filter { $0.isLetter || $0.isNumber }
            }
            let wanted = plain(called)
            let matches = schemas.keys.filter { plain($0) == wanted }
            return matches.count == 1 ? matches[0] : nil
        }
    }

    // MARK: Arguments

    /// Mends one call's arguments, as text, against its tool's schema. The arguments as JSON text, and what was
    /// mended (empty when they were right); nil when they can't be made into an object, so they stay as written.
    static func mend(arguments: String, schema: [String: Any]?) -> (text: String, fixes: Set<Fix>)? {
        guard let (object, mended) = parseObject(arguments) else { return nil }
        var (result, fixes) = mend(object: object, schema: schema)
        if mended { fixes.insert(.json) }
        guard !fixes.isEmpty else { return (arguments, []) }
        return (serialize(result) ?? arguments, fixes)
    }

    /// Mends arguments that are already an object (Anthropic's input) against the schema.
    static func mend(object: [String: Any], schema: [String: Any]?) -> ([String: Any], Set<Fix>) {
        var object = object, fixes = Set<Fix>()
        let properties = schema?["properties"] as? [String: Any] ?? [:]
        // {"name": "read_file", "arguments": {"path": …}} for a tool that takes no "arguments": the call itself.
        if !properties.isEmpty, properties["arguments"] == nil, properties["parameters"] == nil {
            for key in ["arguments", "parameters", "input"] {
                guard let inner = (object[key] as? [String: Any]) ?? (object[key] as? String).flatMap({ parseObject($0)?.object }),
                      Set(object.keys).isSubset(of: [key, "name", "tool", "function", "type"]),
                      !inner.isEmpty, inner.keys.allSatisfy({ properties[$0] != nil }) else { continue }
                object = inner
                fixes.insert(.wrapped)
                break
            }
        }
        for (key, value) in object {
            guard let text = value as? String, let property = properties[key] as? [String: Any] else { continue }
            let types = Set((property["type"] as? [String]) ?? [(property["type"] as? String)].compactMap { $0 })
            if types.isEmpty || types.contains("string") { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if types.contains("object"), let inner = parseObject(trimmed)?.object {
                object[key] = inner
                fixes.insert(.nested)
            } else if types.contains("array"), trimmed.hasPrefix("["),
                      let list = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [Any] {
                object[key] = list
                fixes.insert(.nested)
            } else if types.contains("integer"), let number = Int(trimmed) {
                object[key] = number
                fixes.insert(.quoted)
            } else if types.contains("number"), let number = Double(trimmed), number.isFinite {
                object[key] = number
                fixes.insert(.quoted)
            } else if types.contains("boolean"), ["true", "false"].contains(trimmed.lowercased()) {
                object[key] = trimmed.lowercased() == "true"
                fixes.insert(.quoted)
            }
        }
        return (object, fixes)
    }

    static func serialize(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Text to JSON

    /// The JSON object some text holds, mending what it can; `mended` when it wasn't valid JSON as it was.
    static func parseObject(_ text: String) -> (object: [String: Any], mended: Bool)? {
        // Foundation's reader lets trailing commas through, which JavaScript's and Python's don't: those are mended.
        if let object = jsonObject(text) { return (object, withoutTrailingCommas(text) != text) }
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Arguments encoded twice: a JSON string holding the object.
        if candidate.hasPrefix("\""), let inner = try? JSONSerialization.jsonObject(with: Data(candidate.utf8), options: .fragmentsAllowed) as? String,
           let object = jsonObject(inner) {
            return (object, true)
        }
        candidate = withoutFences(candidate)
        guard let start = candidate.firstIndex(of: "{") else { return nil }
        candidate = String(candidate[start...])
        for step in [balanced, withoutTrailingCommas, withPythonLiterals, withDoubleQuotes] {
            candidate = step(candidate)
            if let object = jsonObject(candidate) { return (object, true) }
        }
        return nil
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    /// The text inside a Markdown code fence, when it is in one.
    static func withoutFences(_ text: String) -> String {
        guard text.hasPrefix("```") else { return text }
        var lines = text.components(separatedBy: "\n")
        lines.removeFirst()
        if lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// The first object in the text, whole: what follows its closing brace is dropped, and an object cut off is
    /// closed (an open string ended, a dangling comma or key dropped, the brackets closed in order).
    static func balanced(_ text: String) -> String {
        var stack: [Character] = [], inString = false, escaped = false
        var result = ""
        for character in text {
            result.append(character)
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true
            case "{": stack.append("}")
            case "[": stack.append("]")
            case "}", "]":
                if stack.last == character { stack.removeLast() }
                if stack.isEmpty { return result }
            default: break
            }
        }
        if inString { result.append("\"") }
        // Cut off after a comma, or after a key with no value: neither can be completed.
        while true {
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasSuffix(",") { result = String(trimmed.dropLast()); continue }
            if trimmed.hasSuffix(":"), let keyStart = trimmed.dropLast().trimmingCharacters(in: .whitespaces).lastIndex(of: "\"").flatMap({ end in
                trimmed[..<end].lastIndex(of: "\"") }) {
                result = String(trimmed[..<keyStart])
                continue
            }
            result = trimmed
            break
        }
        return result + String(stack.reversed())
    }

    /// Commas just before a closing bracket, outside strings, removed.
    static func withoutTrailingCommas(_ text: String) -> String {
        var result = "", inString = false, escaped = false, pendingComma: String?
        for character in text {
            if inString {
                result.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            if let pending = pendingComma {
                if character.isWhitespace { pendingComma = pending + String(character); continue }
                if character != "}" && character != "]" { result += pending } else { result += pending.dropFirst() }
                pendingComma = nil
            }
            if character == "," { pendingComma = ","; continue }
            if character == "\"" { inString = true }
            result.append(character)
        }
        return result + (pendingComma ?? "")
    }

    /// Python's True, False and None, outside strings, as JSON's.
    static func withPythonLiterals(_ text: String) -> String {
        var result = "", word = "", inString = false, escaped = false, quote: Character = "\""
        func flush() {
            result += ["True": "true", "False": "false", "None": "null"][word] ?? word
            word = ""
        }
        for character in text {
            if inString {
                result.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == quote { inString = false }
                continue
            }
            if character.isLetter || character == "_" { word.append(character); continue }
            flush()
            if character == "\"" || character == "'" { inString = true; quote = character }
            result.append(character)
        }
        flush()
        return result
    }

    /// Single-quoted strings ({'path': 'a.txt'}, as Python prints a dict) as double-quoted ones. Only for text with
    /// no double quotes at all, where an apostrophe can't be part of a JSON string.
    static func withDoubleQuotes(_ text: String) -> String {
        guard !text.contains("\""), text.contains("'") else { return text }
        var result = "", inString = false, escaped = false
        for character in text {
            if inString {
                if escaped { escaped = false; result.append(character); continue }
                if character == "\\" { escaped = true; result.append(character); continue }
                if character == "'" { inString = false; result.append("\""); continue }
                result.append(character)
                continue
            }
            if character == "'" { inString = true; result.append("\""); continue }
            result.append(character)
        }
        return result
    }
}
