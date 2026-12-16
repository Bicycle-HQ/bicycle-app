import Base
import Foundation

// Whiteboard elements as cue rows, shaped like island rows so the same cue stage and speaker serve
// both.

extension CueTable {
    /// Selection, then what Canvas last changed, then labelled objects in reading order, then
    /// labelled edges, up to `maxRows`. Keys are element ids, else aliases `w1`, `w2`… never equal
    /// to a board id.
    public static func whiteboard(_ sketchID: String, objects: [CanvasObject], selected: [String] = [],
                                  lit: [String] = [], reserving: Bool = false) -> CueTable {
        let byID = Dictionary(objects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let hiddenIDs = Set(objects.filter(\.hidden).map(\.id))
        let islandIDs = Set(objects.filter { $0.kind == .island }.map(\.id))
        func offered(_ object: CanvasObject) -> Bool {
            guard object.kind != .island, !object.hidden,
                  !CanvasSummary.touchesHidden(object, hiddenIDs: hiddenIDs) else { return false }
            switch object.kind {
            case .edge:
                guard let edge = object.edge, !islandIDs.contains(edge.from), !islandIDs.contains(edge.to)
                else { return false }
                return !(edge.edgeLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .node, .text, .note, .group:
                return !(object.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default:
                return false
            }
        }
        func readingOrder(_ a: CanvasObject, _ b: CanvasObject) -> Bool {
            let rowA = Int((a.frame.minY / 40).rounded(.down)), rowB = Int((b.frame.minY / 40).rounded(.down))
            if rowA != rowB { return rowA < rowB }
            if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
            return a.id < b.id
        }
        let shapes = objects.filter { $0.kind != .edge && offered($0) }.sorted(by: readingOrder)
        let edges = objects.filter { $0.kind == .edge && offered($0) }.sorted { $0.id < $1.id }

        var chosen: [CanvasObject] = []
        var seen = Set<String>()
        let candidates = (selected + lit).compactMap { byID[$0] } + shapes + edges
        for object in candidates where chosen.count < maxRows && offered(object) {
            if seen.insert(object.id).inserted { chosen.append(object) }
        }

        let boardIDs = Set(objects.map(\.id))
        var alias = 0
        let rows = chosen.map { object -> Row in
            var key = object.id
            if !isOfferableKey(key) {
                repeat { alias += 1; key = "w\(alias)" } while boardIDs.contains(key)
            }
            return Row(key: key, address: Address(surface: sketchID, part: object.id),
                       label: whiteboardLabel(object, in: byID))
        }
        // Every non-island element resolves as itself, row or not.
        let elementIDs = Set(objects.filter { $0.kind != .island }.map(\.id))
        return CueTable(rows: rows, surface: .whiteboard, reservedSurface: reserving ? sketchID : nil,
                        elementIDs: elementIDs, elementSurface: sketchID)
    }

    /// Literals cut at 40 characters on a word boundary.
    static func whiteboardLabel(_ object: CanvasObject, in byID: [String: CanvasObject]) -> String {
        let text: String
        let kind: String
        switch object.kind {
        case .edge:
            kind = "arrow"
            let from = object.edge.flatMap { byID[$0.from]?.label } ?? object.edge?.from ?? "?"
            let to = object.edge.flatMap { byID[$0.to]?.label } ?? object.edge?.to ?? "?"
            text = "\(from) → \(to): \(object.edge?.edgeLabel ?? "")"
        case .note: kind = "note"; text = object.label ?? ""
        case .text: kind = "text"; text = object.label ?? ""
        case .group: kind = "group"; text = object.label ?? ""
        default: kind = "node"; text = object.label ?? ""
        }
        return kind + " \"" + cut(text) + "\""
    }
}
