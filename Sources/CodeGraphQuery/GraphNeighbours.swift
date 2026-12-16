import Foundation

public enum CodeGraphNeighbours {
    /// Ranked by summed edge weight, then path; the given paths are never in the result.
    public static func neighbours(databasePath: String, paths: [String], limit: Int = 40) -> [String] {
        guard !paths.isEmpty, limit > 0,
              FileManager.default.fileExists(atPath: databasePath),
              let database = try? GraphDatabase(path: databasePath) else { return [] }
        return neighbours(database: database, paths: paths, limit: limit)
    }

    public static func neighbours(database: GraphDatabase, paths: [String], limit: Int = 40) -> [String] {
        let given = Set(paths)
        var weights: [String: Int] = [:]
        // SQLite caps bound parameters; ask in chunks.
        let list = Array(given).sorted()
        var start = 0
        while start < list.count {
            let chunk = Array(list[start..<min(list.count, start + 400)])
            start += chunk.count
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let sql = """
                SELECT f2.path AS path, SUM(e.weight) AS w FROM file_edges e
                JOIN files f1 ON f1.id IN (e.source_file_id, e.target_file_id)
                JOIN files f2 ON f2.id IN (e.source_file_id, e.target_file_id) AND f2.id != f1.id
                WHERE f1.path IN (\(marks))
                GROUP BY f2.path
                """
            guard let rows = try? database.rows(sql, chunk.map { GraphValue.text($0) }) else { continue }
            for row in rows {
                let path = row.str("path")
                guard !path.isEmpty, !given.contains(path) else { continue }
                weights[path, default: 0] += row.int("w")
            }
        }
        return weights.sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            .prefix(limit).map(\.key)
    }
}
