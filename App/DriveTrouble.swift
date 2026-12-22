import Foundation

/// A drive that holds models but can't give them now: it isn't connected, or macOS can't read it (an input/output
/// error, as from a failing drive or a loose cable). Told from the paths themselves, so it holds for any drive:
/// macOS mounts every drive but the startup disk under /Volumes.
struct DriveTrouble: Hashable {
    /// The drive's name, as Finder shows it.
    let name: String
    /// It isn't connected (no drive of that name is mounted); otherwise it is, but can't be read.
    let disconnected: Bool

    /// The trouble with the drive that holds `path`; nil when the path is on the startup disk or its drive reads
    /// fine, so a file that is simply gone from a working drive is no trouble with the drive.
    static func at(_ path: String) -> DriveTrouble? {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents  // "/", "Volumes", name, …
        guard parts.count >= 3, parts[1] == "Volumes" else { return nil }
        let name = parts[2], root = "/Volumes/" + name
        var info = stat()
        if stat(root, &info) != 0 {
            return DriveTrouble(name: name, disconnected: errno == ENOENT)
        }
        if stat(path, &info) == 0 { return nil }
        if ioErrors.contains(errno) { return DriveTrouble(name: name, disconnected: false) }
        // A path that isn't there says nothing yet: on a drive that fails, listing its top folder fails too.
        if let failure = listingFailure(root), ioErrors.contains(failure) { return DriveTrouble(name: name, disconnected: false) }
        return nil
    }

    /// The troubles of the drives holding these paths, each drive once, by name.
    static func of(_ paths: [String]) -> [DriveTrouble] {
        var seen = Set<String>(), found: [DriveTrouble] = []
        for path in paths {
            guard let trouble = at(path), seen.insert(trouble.name).inserted else { continue }
            found.append(trouble)
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Errors of a drive that is there but can't be read, rather than of a file that isn't.
    private static let ioErrors: Set<Int32> = [EIO, ENXIO, ENODEV, ETIMEDOUT]

    /// The error listing a folder ends with; nil when it lists.
    private static func listingFailure(_ folder: String) -> Int32? {
        guard let directory = opendir(folder) else { return errno }
        defer { closedir(directory) }
        errno = 0
        while readdir(directory) != nil {}
        return errno == 0 ? nil : errno
    }

    /// What's wrong, in a few words: "Backup isn’t connected".
    var short: String { "\(name) " + (disconnected ? "isn’t connected" : "can’t be read") }

    /// One line on what's wrong, for a model's reason and Home.
    var summary: String { short + "." }

    /// What to do about it.
    var advice: String {
        disconnected
            ? "Connect it, and the models on it appear again."
            : "macOS reports an error reading it. Eject it and connect it again; if it still can’t be read, check it with First Aid in Disk Utility."
    }
}
