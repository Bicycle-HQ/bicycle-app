import Foundation

/// Layout budgets cover every snapshot, so a walk changes data without resizing columns or moving the table.
public struct CanvasTable: Codable, Equatable, Sendable {
    public var columns: [String]
    public var rows: [[String]]
    public var columnCharacters: [Int]
    /// Header first, then each row's maximum wrapped height.
    public var rowLines: [Int]

    public init(columns: [String], rows: [[String]], columnCharacters: [Int], rowLines: [Int]) {
        self.columns = columns; self.rows = rows
        self.columnCharacters = columnCharacters; self.rowLines = rowLines
    }

    public func objectIDs(_ id: String) -> [String] {
        [id, id + "_title"] + rowLines.indices.flatMap { row in
            let rowID = "\(id)_\(row + 1)"
            return [rowID] + columns.indices.map { "\(rowID)_c\($0 + 1)" }
        }
    }

    /// Uses the renderer's monospace budget; keeps words together when possible.
    public static func wrapped(_ text: String, characters: Int) -> String {
        let limit = max(1, characters)
        return text.components(separatedBy: "\n").flatMap { paragraph -> [String] in
            var lines: [String] = [], line = ""
            for word in paragraph.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
                if !line.isEmpty && line.count + 1 + word.count > limit { lines.append(line); line = "" }
                var rest = word
                while rest.count > limit {
                    if !line.isEmpty { lines.append(line); line = "" }
                    lines.append(String(rest.prefix(limit)))
                    rest = String(rest.dropFirst(limit))
                }
                if !rest.isEmpty { line += (line.isEmpty ? "" : " ") + rest }
            }
            lines.append(line)
            return lines
        }.joined(separator: "\n")
    }
}
