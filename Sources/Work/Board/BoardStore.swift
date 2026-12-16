import Base
import Runtime
import KnowledgeBase
import Foundation

/// One JSON file per board, published by atomic replace: a reader never sees a partial write. No locking or repair; boards are few.
public struct BoardStore: Sendable {
    public let directory: URL

    public init(directory: URL = SupportDirectories.supportDirectory.appendingPathComponent(
        "boards", isDirectory: true
    )) {
        self.directory = directory
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    private static let decoder = JSONDecoder()

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    public func save(_ board: Board) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(board)
        let staged = directory.appendingPathComponent(".\(board.id.uuidString).staged")
        try data.write(to: staged, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url(for: board.id), withItemAt: staged)
    }

    /// Oldest first. An undecodable file is skipped, not deleted.
    public func loadAll() throws -> [Board] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        var boards: [Board] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let board = try? Self.decoder.decode(Board.self, from: data)
            else { continue }
            boards.append(board)
        }
        return boards.sorted { $0.createdAt < $1.createdAt }
    }

    public func delete(id: UUID) throws {
        let target = url(for: id)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        try FileManager.default.removeItem(at: target)
    }
}
