import AppKit
import CryptoKit
import Foundation
import PDFKit
import UniformTypeIdentifiers
import Vision

/// A document attached to a chat message. The model reads its text; the original is kept in Chats/Files, sealed
/// like its chat (ChatCrypto), so it can be opened again, on this Mac or from a paired phone.
struct ChatFile: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    /// What it is, for people: "PDF", "Word Document", "Text".
    var kind: String
    var bytes: Int
    var pages: Int?
    /// The text was read off pictures of the pages: a scanned PDF.
    var scanned: Bool?
    var text: String
}

/// Reading documents for Chat: PDFs (scanned ones through Vision's text recognition), Word, RTF, OpenDocument,
/// web pages and anything that is text. All of it uses what macOS has built in.
enum Attachments {
    static let maxBytes = 200 << 20
    /// Text kept from one file; a model's context takes far less, and the request is cut to fit (`prompt`).
    static let maxCharacters = 4_000_000
    /// Scanned pages read per PDF: recognition takes about a second a page.
    static let maxScannedPages = 100

    static var folder: URL { AppPaths.support.appendingPathComponent("Chats/Files") }

    /// Where a file's original is kept: a folder named for its ID, holding it sealed under its own name.
    static func url(of file: ChatFile) -> URL {
        folder.appendingPathComponent(file.id.uuidString).appendingPathComponent(safeName(file.name) + ".sealed")
    }

    /// The kept original of the file with this ID: sealed, or, from before chats were encrypted, as it was.
    static func original(id: UUID) -> URL? {
        let directory = folder.appendingPathComponent(id.uuidString)
        return (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first { !$0.lastPathComponent.hasPrefix(".") }
    }

    /// The original's name and bytes. One sealed with the locked-chats key needs `vaultKey`; without it, nil.
    static func contents(id: UUID, vaultKey: SymmetricKey?) -> (name: String, data: Data)? {
        guard let url = original(id: id), let data = try? Data(contentsOf: url) else { return nil }
        guard url.pathExtension == "sealed" else { return (url.lastPathComponent, data) }
        let key: SymmetricKey?
        switch ChatCrypto.seal(of: data) {
        case .device: key = try? ChatCrypto.deviceKey()
        case .vault: key = vaultKey
        case nil: key = nil
        }
        guard let key, let plain = try? ChatCrypto.open(data, id: id, key: key) else { return nil }
        return (url.deletingPathExtension().lastPathComponent, plain)
    }

    /// Keeps a copy of `url` as the original of `file`, sealed with this Mac's key.
    private static func keep(_ url: URL, as file: ChatFile) throws {
        let destination = Self.url(of: file)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sealed = try ChatCrypto.seal(try Data(contentsOf: url), id: file.id, as: .device, key: ChatCrypto.deviceKey())
        try sealed.write(to: destination, options: .atomic)
    }

    /// Seals these files' originals again, as their chat now is. False when one couldn't be.
    @discardableResult
    static func reseal(_ files: [ChatFile], as seal: ChatSeal, vaultKey: SymmetricKey?) -> Bool {
        var done = true
        for file in files {
            guard let (name, data) = contents(id: file.id, vaultKey: vaultKey) else { continue }
            let key = seal == .vault ? vaultKey : try? ChatCrypto.deviceKey()
            guard let key, let sealed = try? ChatCrypto.seal(data, id: file.id, as: seal, key: key) else { done = false; continue }
            let directory = folder.appendingPathComponent(file.id.uuidString)
            let destination = directory.appendingPathComponent(safeName(name) + ".sealed")
            guard (try? sealed.write(to: destination, options: .atomic)) != nil else { done = false; continue }
            // An original from before encryption goes once its sealed copy is there.
            for other in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where other.lastPathComponent != destination.lastPathComponent { try? FileManager.default.removeItem(at: other) }
        }
        return done
    }

    /// Originals kept before chats were encrypted, sealed now with this Mac's key.
    static func sealOld() {
        let fm = FileManager.default
        for directory in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: directory.lastPathComponent), let url = original(id: id),
                  url.pathExtension != "sealed" else { continue }
            reseal([ChatFile(id: id, name: url.lastPathComponent, kind: "", bytes: 0, text: "")], as: .device, vaultKey: nil)
        }
    }

    /// Deletes every original sealed with the locked-chats key: what erasing the locked chats leaves behind.
    static func eraseLocked() {
        let fm = FileManager.default
        for directory in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: directory.lastPathComponent), let url = original(id: id),
                  ChatCrypto.seal(at: url) == .vault else { continue }
            try? fm.removeItem(at: directory)
        }
    }

    /// Where originals opened on this Mac are put, readable, for the app that shows them; emptied when locked
    /// chats lock, and at launch and quit.
    static var opened: URL { FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-opened") }

    /// Opens an original in the app macOS picks for it, from a readable copy only this user can reach.
    static func open(_ file: ChatFile, vaultKey: SymmetricKey?) {
        guard let (name, data) = contents(id: file.id, vaultKey: vaultKey) else { NSSound.beep(); return }
        let fm = FileManager.default
        let directory = opened.appendingPathComponent(file.id.uuidString)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opened.path)
        let url = directory.appendingPathComponent(safeName(name))
        guard (try? data.write(to: url, options: .atomic)) != nil else { NSSound.beep(); return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        NSWorkspace.shared.open(url)
    }

    static func clearOpened() { try? FileManager.default.removeItem(at: opened) }

    /// The types the Attach panel offers along with images.
    static var documentTypes: [UTType] {
        [.pdf, .text, .sourceCode, .json, .commaSeparatedText, .rtf, .rtfd, .html, .xml, .yaml]
            + ["org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc", "org.oasis-open.opendocument.text", "net.daringfireball.markdown"]
                .compactMap { UTType($0) }
    }

    private static let richTypes: [String] = ["org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc",
                                              "org.oasis-open.opendocument.text", "public.rtf", "com.apple.rtfd", "com.apple.flat-rtfd"]

    static func type(of name: String) -> UTType? { UTType(filenameExtension: (name as NSString).pathExtension.lowercased()) }

    /// How Remote Chat hands a kept original to a browser: the type it says, and whether the browser shows it in
    /// place. Shown are only things that can't run anything as Remote Chat's page: PDFs, pictures other than SVG,
    /// and text, sent as plain text, so a web page or an SVG shows as its source. Anything else downloads.
    static func served(_ name: String) -> (type: String, inline: Bool) {
        guard let type = type(of: name) else { return ("application/octet-stream", false) }
        if type.conforms(to: .pdf) { return ("application/pdf", true) }
        if type.conforms(to: .html) || type.conforms(to: .xml) || type.conforms(to: .svg) { return ("text/plain; charset=utf-8", true) }
        if type.conforms(to: .image) { return (type.preferredMIMEType ?? "application/octet-stream", type.preferredMIMEType != nil) }
        // Word, RTF and OpenDocument files are text to macOS, but a browser would show their markup.
        if richTypes.contains(where: { type.conforms(to: UTType($0) ?? .data) }) { return (type.preferredMIMEType ?? "application/octet-stream", false) }
        if type.conforms(to: .text) { return ("text/plain; charset=utf-8", true) }
        return (type.preferredMIMEType ?? "application/octet-stream", false)
    }

    static func isImage(_ name: String) -> Bool { type(of: name)?.conforms(to: .image) == true }

    /// Reads an attached file and keeps its original. Throws a message for people when it can't be read.
    static func read(_ url: URL, name given: String? = nil) throws -> ChatFile {
        let name = safeName(given ?? url.lastPathComponent)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxBytes else { throw Kapitsa.Failure(errorDescription: "\(name) is larger than \(maxBytes >> 20) MB.") }
        let type = type(of: name)
        var file: ChatFile
        if type?.conforms(to: .pdf) == true {
            file = try pdf(url, name: name)
        } else if let type, richTypes.contains(where: { type.conforms(to: UTType($0) ?? .data) }) {
            guard let string = try? NSAttributedString(url: url, options: [:], documentAttributes: nil).string else {
                throw Kapitsa.Failure(errorDescription: "Nearloop couldn’t read \(name).")
            }
            file = ChatFile(name: name, kind: kind(type), bytes: size, text: string)
        } else if type?.conforms(to: .html) == true, let data = try? Data(contentsOf: url) {
            file = ChatFile(name: name, kind: "Web Page", bytes: size, text: HTMLText.readable(decode(data) ?? ""))
        } else if let data = try? Data(contentsOf: url), let text = decode(data) {
            file = ChatFile(name: name, kind: type.map(kind) ?? "Text", bytes: size, text: text)
        } else {
            throw Kapitsa.Failure(errorDescription: "Nearloop can’t read \(name). Attach a PDF, a Word, RTF or text document, or an image.")
        }
        file.bytes = size
        file.text = String(file.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxCharacters))
        guard !file.text.isEmpty else { throw Kapitsa.Failure(errorDescription: "\(name) has no text Nearloop could read.") }
        try keep(url, as: file)
        return file
    }

    /// Reads a file that came as bytes, from a phone.
    static func read(data: Data, name: String) throws -> ChatFile {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nearloop-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(safeName(name))
        try data.write(to: url)
        return try read(url, name: name)
    }

    /// Deletes the originals of these files.
    static func remove(_ files: [ChatFile]) {
        for file in files { try? FileManager.default.removeItem(at: folder.appendingPathComponent(file.id.uuidString)) }
    }

    /// What the model reads for a message's files: each one's text between markers, the whole set at most
    /// `limit` characters, shared evenly, with a note where a file was cut.
    static func prompt(_ files: [ChatFile], limit: Int) -> String {
        guard !files.isEmpty else { return "" }
        let each = max(2_000, limit / files.count)
        return files.map { file in
            var about = file.kind
            if let pages = file.pages { about += ", \(pages) page\(pages == 1 ? "" : "s")" }
            if file.scanned == true { about += ", text read from scanned pages" }
            var body = file.text
            if body.count > each {
                body = String(body.prefix(each)) + "\n\n[Only the first \(each.formatted()) of \(file.text.count.formatted()) characters fit in the model’s context; the rest of \(file.name) was left out.]"
            }
            return "[Attached file: \(file.name) (\(about))]\n\(body)\n[End of \(file.name)]"
        }.joined(separator: "\n\n")
    }

    // MARK: Reading

    private static func pdf(_ url: URL, name: String) throws -> ChatFile {
        guard let document = PDFDocument(url: url) else {
            throw Kapitsa.Failure(errorDescription: "\(name) isn’t a PDF Nearloop can open.")
        }
        if document.isLocked { throw Kapitsa.Failure(errorDescription: "\(name) is password-protected. Unlock it in Preview and attach it again.") }
        let count = document.pageCount
        var pages: [String] = []
        for index in 0..<count {
            autoreleasepool { pages.append(document.page(at: index)?.string ?? "") }
        }
        // A PDF of scans has little or no text of its own: its pages are read as pictures.
        let characters = pages.reduce(0) { $0 + $1.trimmingCharacters(in: .whitespacesAndNewlines).count }
        var scanned = false
        if characters < max(40, count * 25) {
            let read = (0..<min(count, maxScannedPages)).map { index in autoreleasepool { recognize(document.page(at: index)) } }
            if read.reduce(0, { $0 + $1.count }) > characters {
                pages = read
                scanned = true
            }
        }
        let text = pages.enumerated()
            .filter { !$0.element.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { "--- Page \($0.offset + 1) ---\n\($0.element.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: "\n\n")
        var file = ChatFile(name: name, kind: "PDF", bytes: 0, pages: count, text: text)
        if scanned { file.scanned = true }
        if scanned && count > maxScannedPages {
            file.text += "\n\n[Only the first \(maxScannedPages) of \(count) scanned pages were read.]"
        }
        return file
    }

    /// A page's text read off a picture of it, at about 2,000 pixels on its long side.
    private static func recognize(_ page: PDFPage?) -> String {
        guard let page else { return "" }
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return "" }
        let scale = 2000 / max(bounds.width, bounds.height)
        let image = page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .mediaBox)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return "" }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if #available(macOS 13.0, *) { request.automaticallyDetectsLanguage = true }
        try? VNImageRequestHandler(cgImage: cgImage).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// Text in UTF-8 or UTF-16 (with its byte-order mark); nil for anything with zero bytes in it, which is not text.
    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        guard !data.prefix(8192).contains(0) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func kind(_ type: UTType) -> String {
        if type.conforms(to: UTType("org.openxmlformats.wordprocessingml.document") ?? .data) || type.conforms(to: UTType("com.microsoft.word.doc") ?? .data) { return "Word Document" }
        if type.conforms(to: UTType("org.oasis-open.opendocument.text") ?? .data) { return "OpenDocument Text" }
        if type.conforms(to: .rtf) || type.conforms(to: .rtfd) { return "Rich Text" }
        if type.conforms(to: .commaSeparatedText) { return "CSV" }
        if type.conforms(to: .json) { return "JSON" }
        if type.conforms(to: .sourceCode) { return "Code" }
        return "Text"
    }

    /// A file name safe to keep on disk: no folders in it, no leading dot, at most 120 characters.
    static func safeName(_ name: String) -> String {
        var clean = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix(".") { clean = "file" + clean }
        if clean.isEmpty { clean = "file" }
        if clean.count > 120 {
            let ext = (clean as NSString).pathExtension
            clean = String(clean.prefix(110)) + (ext.isEmpty ? "" : "." + ext)
        }
        return clean
    }
}
