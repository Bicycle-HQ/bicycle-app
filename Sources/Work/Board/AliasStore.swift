import Base
import Runtime
import KnowledgeBase
import Foundation

/// The person's name for an archived session, keyed by session id. Kept out of `BoardStore`, whose `loadAll()` decodes every `.json` as a board.
public struct AliasStore: Sendable {
    public let directory: URL

    public init(directory: URL = BoardStore().directory) {
        self.directory = directory
    }

    private var file: URL { directory.appendingPathComponent("session-aliases.json") }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    /// An undecodable file reads as empty: losing aliases must never cost the sidebar.
    public func load() throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }

    /// Atomic replace: a reader sees the old file or the new one, never a partial write.
    public func save(_ aliases: [String: String]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(aliases)
        let staged = directory.appendingPathComponent(".session-aliases.staged")
        try data.write(to: staged, options: .atomic)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: staged)
    }
}
