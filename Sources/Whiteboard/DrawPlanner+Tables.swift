import Base
import Foundation

extension DrawPlanner {
    public static let tableFrameShape = "table-frame"
    public static let tableRowShape = "table-row"
    public static let tableCellShape = "table-cell"
    public static let tableHeaderShape = "table-header"
    public static let tableTitleShape = "table-title"
    public static let tableShapes: Set<String> = [tableFrameShape, tableRowShape, tableCellShape,
                                                   tableHeaderShape, tableTitleShape]
    public static let tableTextShapes: Set<String> = [tableCellShape, tableHeaderShape, tableTitleShape]

    /// 20px monospace with a 12px character advance; title, header and data each reserve their own band.
    static func tableObjects(id: String, title: String, table: CanvasTable,
                             origin: BoardPoint, known: [String: CanvasObject]) -> [CanvasObject] {
        var widths = table.columns.indices.map { column in
            Double(max(6, min(48, table.columnCharacters.indices.contains(column)
                              ? table.columnCharacters[column] : 12))) * 12 + 24
        }
        let contentWidth = widths.reduce(0, +)
        let width = max(240, contentWidth)
        if !widths.isEmpty { widths[widths.count - 1] += width - contentWidth }
        let titleText = CanvasTable.wrapped(title, characters: max(1, Int((width - 24) / 12)))
        let titleHeight = Double(titleText.components(separatedBy: "\n").count) * 25 + 24
        let heights = table.rowLines.map { Double(max(1, $0)) * 25 + 24 }
        let height = titleHeight + heights.reduce(0, +)
        func object(_ key: String, role: String, frame: BoardRect, label: String?, parent: String?) -> CanvasObject {
            var out = known[key] ?? CanvasObject(id: key, kind: .node, frame: frame, label: label,
                                                 author: .model, parentID: parent)
            out.frame = frame; out.label = label; out.parentID = parent
            out.style.shape = role; out.style.marker = cleanLook
            return out
        }
        var paths: [[[Double]]] = []
        var y = titleHeight
        for row in 0...heights.count {
            paths.append([[0, Double(y)], [Double(width), Double(y)]])
            if row < heights.count { y += heights[row] }
        }
        var x: Double = 0
        for column in 0...widths.count {
            paths.append([[Double(x), Double(titleHeight)], [Double(x), Double(height)]])
            if column < widths.count { x += widths[column] }
        }
        var frame = object(id, role: tableFrameShape,
                           frame: BoardRect(origin: origin, size: BoardSize(width: width, height: height)), label: nil, parent: nil)
        frame.style.geometry = CanvasObject.Geometry(width: Double(width), height: Double(height), paths: paths)
        var objects = [frame, object(id + "_title", role: tableTitleShape,
                                    frame: BoardRect(x: origin.x + 12, y: origin.y + 12, width: width - 24, height: titleHeight - 24),
                                    label: titleText, parent: id)]
        y = origin.y + titleHeight
        for (row, rowHeight) in heights.enumerated() {
            let rowID = "\(id)_\(row + 1)"
            objects.append(object(rowID, role: tableRowShape,
                                  frame: BoardRect(x: origin.x, y: y, width: width, height: rowHeight), label: nil, parent: id))
            let cells = row == 0 ? table.columns : (table.rows.indices.contains(row - 1) ? table.rows[row - 1] : [])
            x = origin.x
            for column in table.columns.indices {
                let characters = max(1, Int((widths[column] - 24) / 12))
                let text = CanvasTable.wrapped(cells.indices.contains(column) ? cells[column] : "", characters: characters)
                objects.append(object("\(rowID)_c\(column + 1)", role: row == 0 ? tableHeaderShape : tableCellShape,
                                      frame: BoardRect(x: x + 12, y: y + 12, width: widths[column] - 24, height: rowHeight - 24),
                                      label: text, parent: rowID))
                x += widths[column]
            }
            y += rowHeight
        }
        return objects
    }
}
