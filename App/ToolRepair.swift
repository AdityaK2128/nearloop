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

    /// Mends a call's arguments against its tool's schema. What was right stays as the model wrote it, in its order:
    /// the agent sends the call back with its next request, and the model goes on from how its own calls read.
    static func mend(object: JSONFields, schema: [String: Any]?) -> (JSONFields, Set<Fix>) {
        var object = object, fixes = Set<Fix>()
        let properties = schema?["properties"] as? [String: Any] ?? [:]
        // {"name": "read_file", "arguments": {"path": …}} for a tool that takes no "arguments": the call itself.
        if !properties.isEmpty, properties["arguments"] == nil, properties["parameters"] == nil {
            for key in ["arguments", "parameters", "input"] {
                guard let value = object[key], let inner = value.fields ?? value.string.flatMap({ parseObject($0)?.object }),
                      Set(object.keys).isSubset(of: [key, "name", "tool", "function", "type"]),
                      !inner.isEmpty, inner.keys.allSatisfy({ properties[$0] != nil }) else { continue }
                object = inner
                fixes.insert(.wrapped)
                break
            }
        }
        for key in object.keys {
            let types = allowed(properties[key])
            guard let text = object[key]?.string, !types.isEmpty, !types.contains("string") else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if types.contains("object"), let inner = parseObject(trimmed)?.object {
                object[key] = inner.json
                fixes.insert(.nested)
            } else if types.contains("array"), trimmed.hasPrefix("["), let list = json(trimmed) {
                object[key] = list
                fixes.insert(.nested)
            } else if types.contains("integer"), let number = Int(trimmed) {
                object[key] = JSONText(encoding: number)
                fixes.insert(.quoted)
            } else if types.contains("number"), let number = Double(trimmed), number.isFinite {
                // In the model's own digits, unless it wrote them as JSON can't have them (".5").
                object[key] = json(trimmed) ?? JSONText(encoding: number)
                fixes.insert(.quoted)
            } else if types.contains("boolean"), ["true", "false"].contains(trimmed.lowercased()) {
                object[key] = JSONText(encoding: trimmed.lowercased() == "true")
                fixes.insert(.quoted)
            }
        }
        return (object, fixes)
    }

    /// What JSON Schema says an argument may be ("string", "integer", …); empty when it doesn't say.
    private static func allowed(_ property: Any?) -> Set<String> {
        let type = (property as? [String: Any])?["type"]
        return Set(type as? [String] ?? [type as? String].compactMap { $0 })
    }

    /// The arguments of a call the model wrote as text, where a value that reads as JSON (a package.json's content, a
    /// name like 42) was taken as that: a tool that takes text there gets the text.
    static func asText(_ object: JSONFields, schema: [String: Any]?) -> JSONFields {
        var object = object
        let properties = schema?["properties"] as? [String: Any] ?? [:]
        for key in object.keys {
            let types = allowed(properties[key])
            guard let value = object[key], types.contains("string"), value.kind != "null", !types.contains(value.kind),
                  value.kind != "number" || !types.contains("integer") else { continue }
            object[key] = JSONText(value.text)
        }
        return object
    }

    // MARK: Text to JSON

    /// Text that is a JSON value, as it is written but for trailing commas. Foundation's reader lets those through, and
    /// a byte order mark before the value; JavaScript's and Python's don't.
    static func json(_ text: String) -> JSONText? {
        guard !text.hasPrefix("\u{FEFF}"),
              (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil else { return nil }
        return JSONText(written: Data(withoutTrailingCommas(text).utf8))
    }

    /// The JSON object some text holds, mending what it can; `mended` when it wasn't valid JSON as it was.
    static func parseObject(_ text: String) -> (object: JSONFields, mended: Bool)? {
        if let valid = json(text), let object = valid.fields { return (object, valid.text != text) }
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Arguments encoded twice: a JSON string holding the object.
        if let inner = json(candidate)?.string, let object = json(inner)?.fields {
            return (object, true)
        }
        candidate = withoutFences(candidate)
        guard let start = candidate.firstIndex(of: "{") else { return nil }
        candidate = String(candidate[start...])
        for step in [balanced, withoutTrailingCommas, withPythonLiterals, withDoubleQuotes] {
            candidate = step(candidate)
            if let object = json(candidate)?.fields { return (object, true) }
        }
        return nil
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
