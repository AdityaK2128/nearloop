import Foundation

/// A loop adapter: a folder that makes a model run its middle layers more than once a token, which Splash loads with
/// `--loop-adapter`. Which models take one is Splash's to say (`Splash.Family.loops`, from its own family report);
/// which adapter is the user's, from a folder they downloaded (Home › Loop). Nothing here names a model or a repository.
struct LoopAdapter: Equatable {
    /// The file Splash looks for in an adapter's folder, beside its weights (Splash's `LOOP_ADAPTER_FILES`).
    static let manifest = "loop_adapter_mlx.json"

    let folder: String
    /// The passes it runs over the looped layers, from its manifest; nil when it doesn't say.
    let passes: Int?

    /// The adapter in a folder, or nil when the folder holds none.
    static func read(_ folder: String) -> LoopAdapter? {
        let url = URL(fileURLWithPath: folder).appendingPathComponent(manifest)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return LoopAdapter(folder: folder, passes: (object["num_passes"] as? Int).flatMap { $0 > 0 ? $0 : nil })
    }

    /// The folder's name, which is how adapters are told apart in the menu.
    var name: String { URL(fileURLWithPath: folder).lastPathComponent }
    /// "3 passes", or "Looped" for a manifest that doesn't give its passes.
    var label: String { passes.map { "\($0) passes" } ?? "Looped" }

    /// Hugging Face's search for looped versions of a family ("Looped-Qwen4-35B-A3B"), from the family's own name.
    static func searchURL(family: String) -> URL? {
        var components = URLComponents(string: "https://huggingface.co/models")
        components?.queryItems = [URLQueryItem(name: "search", value: "Looped-" + family)]
        return components?.url
    }
}
