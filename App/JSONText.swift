import Foundation

/// A JSON value as the text it is written as. Decoding JSON and writing it back puts an object's fields in another
/// order and changes how numbers read (0.1 comes back as 0.10000000000000001). Programs don't mind, but a model reads
/// some of it as text: the tools a request offers go into the prompt as they came, and so do an agent's past calls.
/// So Nearloop changes what it passes on in its own text (`JSONFields`), and writes the tools it offers itself as
/// literals, whose fields stay in the order they are typed in.
struct JSONText: Equatable {
    let data: Data

    /// Text that is one JSON value already.
    init(written data: Data) { self.data = data }

    /// A value of Nearloop's own, its objects' fields in alphabetical order; null when JSON can't hold it.
    init(encoding value: Any) {
        let options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys]
        let written = JSONSerialization.isValidJSONObject([value]) ? try? JSONSerialization.data(withJSONObject: value, options: options) : nil
        data = written ?? Data("null".utf8)
    }

    init(_ string: String) { self.init(encoding: string) }

    init(_ items: [JSONText]) {
        var out = Data("[".utf8)
        for (index, item) in items.enumerated() {
            if index > 0 { out.append(UInt8(ascii: ",")) }
            out.append(item.data)
        }
        out.append(UInt8(ascii: "]"))
        data = out
    }

    var text: String { String(decoding: data, as: UTF8.self) }

    /// What it holds, decoded; nil when it isn't JSON after all.
    var value: Any? { try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) }

    /// The string it is; nil for any other value.
    var string: String? { first == UInt8(ascii: "\"") ? value as? String : nil }

    /// The kind of value it is, as JSON Schema names them.
    var kind: String {
        switch first {
        case UInt8(ascii: "\""): return "string"
        case UInt8(ascii: "{"): return "object"
        case UInt8(ascii: "["): return "array"
        case UInt8(ascii: "t"), UInt8(ascii: "f"): return "boolean"
        case UInt8(ascii: "n"): return "null"
        default: return "number"
        }
    }

    private var first: UInt8? { data.first { !JSONScanner.isSpace($0) } }

    /// The fields of the object it is; nil for any other value.
    var fields: JSONFields? { JSONFields(data) }

    /// The items of the list it is, each as it is written; nil for any other value.
    var items: [JSONText]? {
        JSONScanner.parts(of: data) { $0.list() }?.map { JSONText(written: $0) }
    }
}

extension JSONText: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
                    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    init(stringLiteral value: String) { self.init(encoding: value) }
    init(integerLiteral value: Int) { self.init(encoding: value) }
    init(booleanLiteral value: Bool) { self.init(encoding: value) }
    init(arrayLiteral elements: JSONText...) { self.init(elements) }
    init(dictionaryLiteral elements: (String, JSONText)...) {
        var fields = JSONFields()
        for (key, value) in elements { fields[key] = value }
        self = fields.json
    }
}

/// A JSON object's fields in the order they are written, each value as its own text. Whatever isn't changed goes on
/// as it came; only the white space between the fields is left out.
struct JSONFields {
    private var fields: [(name: JSONText, key: String, value: JSONText)] = []

    init() {}

    /// Opens an object; nil when the text isn't one. What its values hold isn't looked at, only where each one ends.
    init?(_ data: Data) {
        guard let parts = JSONScanner.parts(of: data, { $0.object() }) else { return nil }
        for index in stride(from: 0, to: parts.count, by: 2) {
            let name = JSONText(written: parts[index])
            guard let key = name.string else { return nil }
            fields.append((name, key, JSONText(written: parts[index + 1])))
        }
    }

    /// An object of Nearloop's own, its fields in alphabetical order. A value that is `JSONText` goes as it is.
    init(_ object: [String: Any]) {
        fields = object.sorted { $0.key < $1.key }.map { key, value in
            (JSONText(key), key, value as? JSONText ?? JSONText(encoding: value))
        }
    }

    var keys: [String] { fields.map(\.key) }
    var isEmpty: Bool { fields.isEmpty }

    /// A field's value: the last one's when a key comes twice, as most readers take it. Setting a field leaves it
    /// where it was, or puts a new one at the end; nil takes it out.
    subscript(key: String) -> JSONText? {
        get { fields.last { $0.key == key }?.value }
        set {
            guard let newValue else { return fields.removeAll { $0.key == key } }
            guard let place = fields.firstIndex(where: { $0.key == key }) else {
                return fields.append((JSONText(key), key, newValue))
            }
            fields[place].value = newValue
            // A key that came twice keeps one place, so no reader finds the old value.
            fields = fields.enumerated().filter { $0.offset == place || $0.element.key != key }.map(\.element)
        }
    }

    var data: Data {
        var out = Data()
        out.reserveCapacity(fields.reduce(2) { $0 + $1.name.data.count + $1.value.data.count + 2 })
        out.append(UInt8(ascii: "{"))
        for (index, field) in fields.enumerated() {
            if index > 0 { out.append(UInt8(ascii: ",")) }
            out.append(field.name.data)
            out.append(UInt8(ascii: ":"))
            out.append(field.value.data)
        }
        out.append(UInt8(ascii: "}"))
        return out
    }

    var json: JSONText { JSONText(written: data) }
    var text: String { json.text }
}

/// Finds where the parts of a JSON object or list start and end, without reading what is inside them, so a request
/// with megabytes of images in it is gone through once, quickly.
private struct JSONScanner {
    private let bytes: UnsafeBufferPointer<UInt8>
    private var at = 0

    /// The parts `read` finds in `data`, when nothing but white space comes after them.
    static func parts(of data: Data, _ read: (inout JSONScanner) -> [Range<Int>]?) -> [Data]? {
        let found = data.withUnsafeBytes { raw -> [Range<Int>]? in
            var scanner = JSONScanner(bytes: raw.bindMemory(to: UInt8.self))
            guard let parts = read(&scanner), scanner.next() == nil else { return nil }
            return parts
        }
        return found?.map { data[data.startIndex + $0.lowerBound..<data.startIndex + $0.upperBound] }
    }

    private init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
        // The byte order mark some apps start their requests with.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { at = 3 }
    }

    /// An object's fields: each one's name, then its value.
    mutating func object() -> [Range<Int>]? {
        parts(from: UInt8(ascii: "{"), to: UInt8(ascii: "}")) { scanner in
            guard scanner.next() == UInt8(ascii: "\""), let name = scanner.string(), scanner.take(UInt8(ascii: ":")),
                  let value = scanner.value() else { return nil }
            return [name, value]
        }
    }

    mutating func list() -> [Range<Int>]? {
        parts(from: UInt8(ascii: "["), to: UInt8(ascii: "]")) { scanner in scanner.value().map { [$0] } }
    }

    private mutating func parts(from open: UInt8, to close: UInt8, _ one: (inout JSONScanner) -> [Range<Int>]?) -> [Range<Int>]? {
        guard take(open) else { return nil }
        var found: [Range<Int>] = []
        while !take(close) {
            guard let part = one(&self) else { return nil }
            found += part
            guard take(UInt8(ascii: ",")) || next() == close else { return nil }
        }
        return found
    }

    /// The byte that comes next, past any white space; nil at the end.
    private mutating func next() -> UInt8? {
        while at < bytes.count {
            guard Self.isSpace(bytes[at]) else { return bytes[at] }
            at += 1
        }
        return nil
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard next() == byte else { return false }
        at += 1
        return true
    }

    /// Goes past the value that comes next.
    private mutating func value() -> Range<Int>? {
        guard let first = next() else { return nil }
        let start = at
        switch first {
        case UInt8(ascii: "\""):
            return string()
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            while at < bytes.count {
                switch bytes[at] {
                case UInt8(ascii: "\""):
                    guard string() != nil else { return nil }
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
                default: break
                }
                at += 1
                if depth == 0 { return start..<at }
            }
            return nil
        default:  // a number, true, false or null
            while at < bytes.count, !Self.isSpace(bytes[at]), !",]}".utf8.contains(bytes[at]) { at += 1 }
            return at > start ? start..<at : nil
        }
    }

    /// Goes past the string whose opening quote comes next: to the first quote no backslash escapes.
    private mutating func string() -> Range<Int>? {
        guard let base = bytes.baseAddress else { return nil }
        let start = at
        at += 1
        while at < bytes.count, let found = memchr(base + at, Int32(UInt8(ascii: "\"")), bytes.count - at) {
            let quote = UnsafeRawPointer(found) - UnsafeRawPointer(base)
            var before = quote - 1
            while before > start, bytes[before] == UInt8(ascii: "\\") { before -= 1 }
            at = quote + 1
            if (quote - 1 - before) % 2 == 0 { return start..<at }
        }
        return nil
    }

    static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }
}
