import Base
import Foundation

/// Reads the selection as a workflow from the page's elements, since the lift treats free text and
/// diamonds as decoration. A note near an arrow's path is that edge's condition.
public enum WorkflowDrawing {

    public static let tolerance: Double = 16
    public static let margin: Double = 40
    static let sampleStep: Double = 4

    /// `selected`: stamp ids, `user-` ids or element ids.
    public static func describe(elements: [MappableElement], selected: [String]) -> String? {
        guard let reading = read(elements: elements, selected: selected) else { return nil }
        let boxes = reading.boxes, notes = reading.notes, arrows = reading.arrows, boundText = reading.boundText

        func box(bound id: String?, at point: BoardPoint?) -> Box? {
            if let id, let bound = boxes.first(where: { $0.element.id == id }) { return bound }
            guard let point else { return nil }
            return boxes.first { bounds(of: $0.element).insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
        }

        let paths = arrows.map(path(of:))
        var arrowNotes: [[String]] = Array(repeating: [], count: arrows.count)
        var looseNotes: [String] = []
        for note in notes {
            let distances = paths.map { distance(from: $0, to: note.frame) }
            if let nearest = distances.indices.min(by: { distances[$0] < distances[$1] }),
               distances[nearest] <= tolerance {
                arrowNotes[nearest].append(note.text)
            } else {
                looseNotes.append(note.text)
            }
        }

        var lines = ["Boxes:"]
        for box in boxes {
            lines.append("- \(box.key) \(quoted(box.label) ?? "(no label)")" + (box.shape == "rectangle" ? "" : " [\(box.shape)]"))
        }
        if !arrows.isEmpty {
            lines.append("Arrows:")
            for (index, arrow) in arrows.enumerated() {
                let path = paths[index]
                let from = box(bound: arrow.startBindingElementID, at: path.first)?.key ?? "?"
                let to = box(bound: arrow.endBindingElementID, at: path.last)?.key ?? "?"
                var line = "- \(from) -> \(to)"
                if let label = quoted(boundText[arrow.id]) { line += " label \(label)" }
                if !arrowNotes[index].isEmpty {
                    line += " notes on it: " + arrowNotes[index].compactMap(quoted).joined(separator: ", ")
                }
                lines.append(line)
            }
        }
        if !looseNotes.isEmpty {
            lines.append("Notes:")
            lines += looseNotes.compactMap(quoted).map { "- " + $0 }
        }
        return lines.joined(separator: "\n")
    }

    struct Box { let element: MappableElement; let key: String; var label: String?; let shape: String }
    struct Note { let text: String; let frame: BoardRect }
    struct Reading {
        var boxes: [Box]
        var notes: [Note]
        var arrows: [MappableElement]
        var boundText: [String: String]
    }

    /// The boxes `describe` names, by key, with each one's board object id.
    public static func boxes(elements: [MappableElement], selected: [String])
        -> [(key: String, objectID: String, label: String?)] {
        guard let reading = read(elements: elements, selected: selected) else { return [] }
        return reading.boxes.map { box in
            (box.key, box.element.customData?.id ?? ElementMapping.mintedID(for: box.element.id), box.label)
        }
    }

    static func read(elements: [MappableElement], selected: [String]) -> Reading? {
        let live = elements.filter { !$0.id.hasSuffix(ElementMapping.connectorSuffix) }
        let wanted = Set(selected)
        let picked = live.filter { element in
            wanted.contains(element.id) || wanted.contains(ElementMapping.mintedID(for: element.id))
                || element.customData.map { wanted.contains($0.id) } == true
        }
        guard !picked.isEmpty else { return nil }
        let pickedBounds = picked.map(bounds(of:))
        let pickedIDs = Set(picked.map(\.id))
        let pickedAndBound = Set(picked.compactMap(\.containerId)).union(pickedIDs)
        let inScope = live.filter { element in
            if pickedAndBound.contains(element.id) { return true }
            if let container = element.containerId { return pickedAndBound.contains(container) }
            // A stamped element the page did not report was left out on purpose.
            guard element.customData == nil else { return false }
            let box = bounds(of: element)
            return pickedBounds.contains { distance(between: box, and: $0) <= margin }
        }
        var boundText: [String: String] = [:]
        for text in inScope where text.type == "text" {
            guard let container = text.containerId, let value = clean(text.text) else { continue }
            boundText[container] = [boundText[container], value].compactMap { $0 }.joined(separator: " ")
        }

        var boxes: [Box] = []
        var notes: [Note] = []
        var arrows: [MappableElement] = []
        for element in inScope {
            switch element.type {
            case "rectangle", "ellipse", "diamond":
                let label = boundText[element.id]
                if element.customData?.kind == "note" {
                    if let label { notes.append(Note(text: label, frame: bounds(of: element))) }
                } else {
                    boxes.append(Box(element: element, key: "n\(boxes.count + 1)", label: label,
                                     shape: element.type))
                }
            case "arrow", "line":
                arrows.append(element)
            case "text" where element.containerId == nil:
                if let text = clean(element.text) { notes.append(Note(text: text, frame: bounds(of: element))) }
            default:
                break
            }
        }
        guard !boxes.isEmpty || !arrows.isEmpty else { return nil }

        notes = notes.filter { note in
            let centre = BoardPoint(x: note.frame.midX, y: note.frame.midY)
            guard let index = boxes.firstIndex(where: { bounds(of: $0.element).contains(centre) }) else { return true }
            boxes[index].label = [boxes[index].label, note.text].compactMap { $0 }.joined(separator: " ")
            return false
        }
        return Reading(boxes: boxes, notes: notes, arrows: arrows, boundText: boundText)
    }

    // MARK: - Geometry

    static func bounds(of element: MappableElement) -> BoardRect {
        if let points = element.points, points.count > 1 {
            let path = path(of: element)
            let xs = path.map(\.x), ys = path.map(\.y)
            return BoardRect(x: xs.min() ?? element.x, y: ys.min() ?? element.y,
                          width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0))
        }
        return BoardRect(x: element.x, y: element.y, width: element.width, height: element.height).standardized
    }

    static func path(of element: MappableElement) -> [BoardPoint] {
        if let points = element.points, points.count > 1 {
            return points.compactMap { point in
                point.count >= 2 ? BoardPoint(x: element.x + point[0], y: element.y + point[1]) : nil
            }
        }
        return [BoardPoint(x: element.x, y: element.y),
                BoardPoint(x: element.x + element.width, y: element.y + element.height)]
    }

    static func distance(from path: [BoardPoint], to rect: BoardRect) -> Double {
        guard let first = path.first else { return .infinity }
        var best = distance(from: first, to: rect)
        for (start, end) in zip(path, path.dropFirst()) {
            let length = hypot(end.x - start.x, end.y - start.y)
            let steps = max(1, Int((length / sampleStep).rounded(.up)))
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                let point = BoardPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                best = min(best, distance(from: point, to: rect))
                if best == 0 { return 0 }
            }
        }
        return best
    }

    static func distance(between a: BoardRect, and b: BoardRect) -> Double {
        let dx = max(b.minX - a.maxX, 0, a.minX - b.maxX)
        let dy = max(b.minY - a.maxY, 0, a.minY - b.maxY)
        return hypot(dx, dy)
    }

    static func distance(from point: BoardPoint, to rect: BoardRect) -> Double {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }

    private static func clean(_ text: String?) -> String? {
        let value = text?.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    private static func quoted(_ text: String?) -> String? {
        clean(text).map { "\"\($0)\"" }
    }
}
