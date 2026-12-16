import Base
import Foundation
import Synchronization

/// Only models with `visibility: "list"` in the person's `models_cache.json` are sent; otherwise `-m` is omitted.
/// Re-read when the file's modification time changes; `nil` when unreadable, and the chosen model is sent unchecked.
public enum CodexModelList {
    private struct Cached {
        var path: String
        var modified: Date
        var models: Set<String>
    }
    private static let cache = Mutex<Cached?>(nil)

    /// `BICYCLE_CODEX_MODELS_CACHE` overrides it in debug builds only.
    public static func cachePath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        #if DEBUG
        if let override = environment["BICYCLE_CODEX_MODELS_CACHE"], !override.isEmpty { return override }
        #endif
        let home = environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.codex")
        return home + "/models_cache.json"
    }

    public static func listed(path: String = cachePath()) -> Set<String>? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        if let hit = cache.withLock({ $0 }), hit.path == path, hit.modified == modified { return hit.models }
        guard let data = FileManager.default.contents(atPath: path),
              let models = parse(data) else { return nil }
        cache.withLock { $0 = Cached(path: path, modified: modified, models: models) }
        return models
    }

    static func parse(_ data: Data) -> Set<String>? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["models"] as? [[String: Any]] else { return nil }
        let slugs = entries.compactMap { entry -> String? in
            guard entry["visibility"] as? String == "list" else { return nil }
            return (entry["slug"] as? String) ?? (entry["id"] as? String)
        }
        return slugs.isEmpty ? nil : Set(slugs)
    }

    public struct Decision: Sendable, Equatable {
        public var requested: String?
        /// `nil` when `-m` is omitted.
        public var sent: String?
        /// `listed`, `not_listed`, `list_unreadable` or `none_requested`.
        public var reason: String
    }

    public static func decide(_ model: String?, listed: Set<String>? = listed()) -> Decision {
        guard let model, !model.isEmpty else { return Decision(requested: nil, sent: nil, reason: "none_requested") }
        guard let listed else { return Decision(requested: model, sent: model, reason: "list_unreadable") }
        if listed.contains(model) { return Decision(requested: model, sent: model, reason: "listed") }
        return Decision(requested: model, sent: nil, reason: "not_listed")
    }
}
