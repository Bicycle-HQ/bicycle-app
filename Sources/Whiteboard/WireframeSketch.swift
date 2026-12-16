import Base
import Foundation

/// Draws a low-fidelity mockup as a rough sketch of each screen. The model writes only the `Spec`;
/// this file owns every position.
public enum WireframeSketch {

    // MARK: The structure the model writes

    public struct Spec: Equatable, Sendable {
        public struct Part: Equatable, Sendable {
            public var id: String?
            public var kind: Kind
            public var label: String
            public var labels: [String]
            public var note: String?
            public var on = false
            /// A marked part is boxed and noted, so the changed screen is drawn once.
            public var mark: Mark = .none
        }

        public enum Mark: String, Sendable {
            case none, added, edited, removed
        }

        public enum Kind: String, Sendable, CaseIterable {
            case title, text, field, area, button, buttons, cards, image, checkbox, toggle, list
        }

        public struct Screen: Equatable, Sendable {
            public var id: String
            public var title: String
            public var parts: [Part]
        }

        public struct Step: Equatable, Sendable {
            public var from: String
            public var part: String?
            public var to: String
            public var action: String
        }

        public var screens: [Screen]
        public var steps: [Step]

        public var summary: String {
            var lines: [String] = []
            for (index, screen) in screens.enumerated() {
                lines.append("Screen \(index + 1), \(screen.title):")
                for part in screen.parts {
                    let label = part.kind == .buttons ? part.labels.joined(separator: " | ")
                        : part.kind == .field && !part.labels.isEmpty
                        ? part.label + "\" with button \"" + part.labels.joined(separator: "\", \"") : part.label
                    lines.append("- \(part.kind.rawValue) \"\(label)\"" + (part.on ? " on" : "")
                                 + (part.note.map { " (\($0))" } ?? ""))
                }
            }
            let names = Dictionary(screens.enumerated().map { ($1.id, "screen \($0 + 1)") }) { first, _ in first }
            for step in steps {
                lines.append("Step: on \(names[step.from] ?? step.from), \(step.action) -> \(names[step.to] ?? step.to)")
            }
            return lines.joined(separator: "\n")
        }
    }

    public static let maxScreens = 5
    public static let maxParts = 10
    public static let maxNotesPerScreen = 4

    /// `nil` when no screen has a part.
    public static func spec(fromReply reply: String) -> Spec? {
        guard let open = reply.firstIndex(of: "{"), let close = reply.lastIndex(of: "}"), open < close,
              let object = (try? JSONSerialization.jsonObject(with: Data(reply[open...close].utf8))) as? [String: Any]
        else { return nil }
        return spec(object)
    }

    static func spec(_ object: [String: Any]) -> Spec? {
        func text(_ value: Any?) -> String? {
            let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        var screens: [Spec.Screen] = []
        var seen = Set<String>()
        for (index, raw) in ((object["screens"] as? [[String: Any]]) ?? []).enumerated() {
            guard screens.count < maxScreens else { break }
            var id = text(raw["id"]) ?? "s\(index + 1)"
            if !seen.insert(id).inserted { id = "s\(index + 1)_\(screens.count)"; seen.insert(id) }
            var notes = 0
            let parts: [Spec.Part] = ((raw["parts"] as? [[String: Any]]) ?? []).compactMap { part in
                let kind = text(part["kind"]).flatMap { Spec.Kind(rawValue: $0.lowercased()) } ?? .text
                let labels = ((part["labels"] as? [Any]) ?? []).compactMap(text)
                let label = text(part["label"]) ?? labels.first ?? ""
                if kind != .image, label.isEmpty { return nil }
                let rowKind = kind == .buttons || kind == .cards
                var note = text(part["note"])
                if note != nil {
                    if notes >= maxNotesPerScreen { note = nil } else { notes += 1 }
                }
                return Spec.Part(id: text(part["id"]), kind: kind,
                                 label: label, labels: rowKind ? (labels.isEmpty ? [label] : labels)
                                     : kind == .field ? labels.filter { $0 != label } : [],
                                 note: note, on: (part["on"] as? Bool) ?? false)
            }
            guard !parts.isEmpty else { continue }
            screens.append(Spec.Screen(id: id, title: text(raw["title"]) ?? "Screen \(screens.count + 1)",
                                       parts: Array(parts.prefix(maxParts))))
        }
        guard !screens.isEmpty else { return nil }
        let ids = Set(screens.map(\.id))
        let steps: [Spec.Step] = ((object["steps"] as? [[String: Any]]) ?? []).compactMap { step in
            guard let from = text(step["from"]), let to = text(step["to"]), ids.contains(from), ids.contains(to)
            else { return nil }
            return Spec.Step(from: from, part: text(step["part"]), to: to, action: text(step["action"]) ?? "")
        }
        return Spec(screens: screens, steps: steps)
    }

    // MARK: From a screen description

    /// The start screen when the description says how it is reached, then the changed screen: added
    /// or edited parts boxed, removed parts struck through.
    public static func spec(_ description: ScreenDescription) -> Spec {
        func part(_ p: ScreenDescription.Part, mark: Spec.Mark) -> Spec.Part {
            let kind = Spec.Kind(rawValue: p.kind) ?? .text
            var note = p.note
            if note == nil, mark == .added { note = "New" }
            if note == nil, mark == .edited { note = "Changed" }
            if mark == .removed { note = "Removed" + (p.note.map { ": " + $0 } ?? "") }
            return Spec.Part(id: p.id, kind: kind, label: p.label, labels: p.labels, note: note, mark: mark)
        }
        var screens: [Spec.Screen] = []
        var steps: [Spec.Step] = []
        if let reach = description.reach {
            screens.append(Spec.Screen(id: "reach", title: reach.title,
                                       parts: reach.parts.map { part($0, mark: .none) }))
        }
        var parts = description.withChange.map { item -> Spec.Part in
            part(item.part, mark: item.mark == .added ? .added : item.mark == .edited ? .edited : .none)
        }
        for (index, old) in description.parts.enumerated() where description.removed.contains(old.id) {
            let before = description.parts[..<index].last { !description.removed.contains($0.id) }
            let at = before.flatMap { b in parts.firstIndex { $0.id == b.id } }.map { $0 + 1 } ?? 0
            parts.insert(part(old, mark: .removed), at: min(at, parts.count))
        }
        let title = description.screen.prefix(1).uppercased() + description.screen.dropFirst()
            + (description.change.isEmpty ? "" : ", with " + description.change)
        screens.append(Spec.Screen(id: "screen", title: title, parts: Array(parts.prefix(maxParts + 4))))
        if let reach = description.reach {
            steps.append(Spec.Step(from: "reach", part: reach.control, to: "screen",
                                   action: reach.action.isEmpty ? "Open it" : reach.action))
        }
        return Spec(screens: screens, steps: steps)
    }

    // MARK: Layout

    static let frameWidth: Double = 340
    static let padding: Double = 18
    static let frameGap: Double = 230
    static let noteWidth: Double = 200
    static let noteGap: Double = 44
    static let rowGap: Double = 70
    static let lineHeight: Double = 26
    static let charWidth: Double = 11
    static let partGap: Double = 14

    /// The maximized whiteboard. Screens wrap to the row count that fits largest here.
    public static let viewport = (width: 1392.0, height: 607.0)

    struct Layout {
        var paths: [[[Double]]] = []
        var captions: [CanvasObject.Geometry.Caption] = []

        mutating func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            paths.append([[x, y], [x + w, y], [x + w, y + h], [x, y + h], [x, y]])
        }

        mutating func line(_ points: [[Double]]) { paths.append(points) }

        mutating func caption(_ text: String, _ x: Double, _ y: Double) {
            captions.append(CanvasObject.Geometry.Caption(text, x: x, y: y))
        }

        mutating func arrow(_ points: [[Double]]) {
            guard points.count >= 2 else { return }
            line(points)
            let end = points[points.count - 1], before = points[points.count - 2]
            let angle = atan2(end[1] - before[1], end[0] - before[0])
            for turn in [Double.pi * 0.84, -Double.pi * 0.84] {
                line([end, [end[0] + 14 * cos(angle + turn), end[1] + 14 * sin(angle + turn)]])
            }
        }

        mutating func append(_ other: Layout, dx: Double, dy: Double) {
            paths += other.paths.map { $0.map { [$0[0] + dx, $0[1] + dy] } }
            captions += other.captions.map { CanvasObject.Geometry.Caption($0.text, x: $0.x + dx, y: $0.y + dy) }
        }
    }

    static func wrap(_ text: String, width: Double) -> [String] {
        let budget = max(4, Int(width / charWidth))
        var lines: [String] = []
        var current = ""
        for word in text.split(separator: " ") {
            let next = current.isEmpty ? String(word) : current + " " + word
            if next.count <= budget || current.isEmpty {
                current = next
            } else {
                lines.append(current)
                current = String(word)
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines.isEmpty ? [""] : lines
    }

    static func textWidth(_ text: String) -> Double { Double(text.count) * charWidth }

    struct Block {
        var layout = Layout()
        var width: Double = 0
        var height: Double = 0
        var frameX: Double = 0
        var frameTop: Double = 0
        var frameBottom: Double = 0
        /// Keyed by part id, label and button words, lower case.
        var anchors: [String: [Double]] = [:]
    }

    static func block(_ screen: Spec.Screen, number: Int) -> Block {
        var out = Block()
        let inner = frameWidth - 2 * padding
        let hasNotes = screen.parts.contains { $0.note != nil }
        let x = hasNotes ? noteWidth + noteGap : 0
        let titleLines = wrap("\(number). " + screen.title, width: frameWidth)
        for (row, text) in titleLines.enumerated() { out.layout.caption(text, x, Double(row) * lineHeight) }
        let top = Double(titleLines.count) * lineHeight + 10
        var y = top + padding
        var noted: [(note: String, midY: Double)] = []
        func anchor(_ key: String?, _ point: [Double]) {
            guard let key = key?.lowercased(), !key.isEmpty, out.anchors[key] == nil else { return }
            out.anchors[key] = point
        }
        for part in screen.parts {
            let x0 = x + padding
            var right = x0 + inner
            let startY = y
            var rowAnchors: [(String, [Double])] = []
            switch part.kind {
            case .title:
                let lines = wrap(part.label, width: inner)
                for (row, text) in lines.enumerated() { out.layout.caption(text, x0, y + Double(row) * lineHeight) }
                y += Double(lines.count) * lineHeight + 4
                let width = min(inner, lines.map(textWidth).max() ?? inner)
                out.layout.line([[x0, y], [x0 + width, y]])
                right = x0 + width
                y += 6
            case .text:
                let lines = wrap(part.label, width: inner)
                for (row, text) in lines.enumerated() { out.layout.caption(text, x0, y + Double(row) * lineHeight) }
                y += Double(lines.count) * lineHeight
                right = x0 + min(inner, lines.map(textWidth).max() ?? inner)
            case .field, .area:
                let lines = wrap(part.label, width: inner)
                for (row, text) in lines.enumerated() { out.layout.caption(text, x0, y + Double(row) * lineHeight) }
                y += Double(lines.count) * lineHeight + 2
                let height: Double = part.kind == .field ? 34 : 76
                var fieldWidth = inner
                if part.kind == .field, !part.labels.isEmpty {
                    var bx = x0 + inner
                    for label in part.labels.reversed() {
                        let text = wrap(label, width: inner / 2 - 28).first ?? label
                        let width = min(inner / 2, textWidth(text) + 28)
                        bx -= width
                        out.layout.rect(bx, y - 2, width, 38)
                        out.layout.caption(text, bx + 14, y + 4)
                        rowAnchors.append((label, [bx + width, y + 17]))
                        bx -= 10
                    }
                    fieldWidth = max(60, bx - x0)
                }
                out.layout.rect(x0, y, fieldWidth, height)
                y += height + (part.kind == .field && !part.labels.isEmpty ? 2 : 0)
            case .button:
                let label = wrap(part.label, width: inner - 28).first ?? part.label
                let width = min(inner, textWidth(label) + 28)
                out.layout.rect(x0, y, width, 38)
                out.layout.caption(label, x0 + 14, y + 6)
                right = x0 + width
                y += 38
            case .buttons, .cards:
                let height: Double = part.kind == .cards ? 58 : 38
                var rows: [[(String, String, Double)]] = [[]]
                var used: Double = 0
                for label in part.labels {
                    let text = wrap(label, width: inner - 28).first ?? label
                    let width = part.kind == .cards ? (inner - 10) / 2 : min(inner, textWidth(text) + 28)
                    if used > 0, used + 10 + width > inner + 0.5 { rows.append([]); used = 0 }
                    used += (used > 0 ? 10 : 0) + width
                    rows[rows.count - 1].append((label, text, width))
                }
                for (number, row) in rows.enumerated() {
                    let total = row.map(\.2).reduce(0, +) + Double(max(0, row.count - 1)) * 10
                    var bx = part.kind == .cards ? x0 : x0 + inner - total
                    for (label, text, width) in row {
                        out.layout.rect(bx, y, width, height)
                        out.layout.caption(text, bx + 14, y + (height - lineHeight) / 2)
                        rowAnchors.append((label, [bx + width, y + height / 2]))
                        bx += width + 10
                    }
                    y += height + (number < rows.count - 1 ? 10 : 0)
                }
            case .image:
                if !part.label.isEmpty {
                    out.layout.caption(wrap(part.label, width: inner).first ?? part.label, x0, y)
                    y += lineHeight
                }
                out.layout.rect(x0, y, inner, 100)
                out.layout.line([[x0, y], [x0 + inner, y + 100]])
                out.layout.line([[x0 + inner, y], [x0, y + 100]])
                y += 100
            case .checkbox, .toggle:
                let mark: Double = part.kind == .checkbox ? 20 : 40
                if part.kind == .checkbox {
                    out.layout.rect(x0, y + 3, 20, 20)
                    if part.on { out.layout.line([[x0 + 4, y + 13], [x0 + 9, y + 19], [x0 + 17, y + 6]]) }
                } else {
                    out.layout.rect(x0, y + 3, 40, 20)
                    out.layout.rect(x0 + (part.on ? 23 : 3), y + 6, 14, 14)
                    if part.on { out.layout.line([[x0 + 25, y + 13], [x0 + 35, y + 13]]) }
                }
                let lines = wrap(part.label, width: inner - mark - 10)
                for (row, text) in lines.enumerated() {
                    out.layout.caption(text, x0 + mark + 10, y + Double(row) * lineHeight)
                }
                y += Double(lines.count) * lineHeight
            case .list:
                if !part.label.isEmpty {
                    out.layout.caption(wrap(part.label, width: inner).first ?? part.label, x0, y)
                    y += lineHeight
                }
                for row in 0..<3 {
                    let rowY = y + Double(row) * 24 + 12
                    out.layout.rect(x0, rowY - 5, 10, 10)
                    out.layout.line([[x0 + 18, rowY], [x0 + inner * (row == 1 ? 0.7 : 0.85), rowY]])
                }
                y += 3 * 24
            }
            switch part.mark {
            case .added, .edited:
                out.layout.rect(x0 - 8, startY - 6, inner + 16, y - startY + 12)
                if part.mark == .added { out.layout.rect(x0 - 11, startY - 9, inner + 22, y - startY + 18) }
            case .removed:
                out.layout.line([[x0 - 6, startY - 2], [x0 + inner + 6, y + 2]])
                out.layout.line([[x0 - 6, y + 2], [x0 + inner + 6, startY - 2]])
            case .none:
                break
            }
            let midY = (startY + y) / 2
            let point = [min(right, x0 + inner), midY]
            anchor(part.id, point)
            anchor(part.label, point)
            for (label, at) in rowAnchors { anchor(label, at) }
            for label in part.labels { anchor(label, point) }
            if let note = part.note { noted.append((note, midY)) }
            y += partGap
        }
        let bottom = y - partGap + padding
        out.layout.rect(x, top, frameWidth, bottom - top)

        var noteBottom = top
        for item in noted {
            let lines = wrap(item.note, width: noteWidth)
            let height = Double(lines.count) * lineHeight
            let noteTop = max(item.midY - height / 2, noteBottom + 8)
            for (row, text) in lines.enumerated() {
                out.layout.caption(text, x - noteGap - textWidth(text), noteTop + Double(row) * lineHeight)
            }
            out.layout.line([[x - noteGap + 6, noteTop + height / 2], [x + padding - 10, item.midY]])
            noteBottom = noteTop + height
        }
        out.frameX = x
        out.frameTop = top
        out.frameBottom = bottom
        out.width = x + frameWidth
        out.height = max(bottom, noteBottom)
        return out
    }

    static func anchor(_ part: String?, in block: Block) -> [Double]? {
        guard let key = part?.lowercased(), !key.isEmpty else { return nil }
        if let found = block.anchors[key] { return found }
        return block.anchors.first { $0.key.contains(key) || key.contains($0.key) }?.value
    }

    static func place(_ blocks: [Block], spec: Spec, columns: Int)
        -> (origins: [[Double]], width: Double, height: Double, lanes: [Int]) {
        let rows = stride(from: 0, to: blocks.count, by: columns).map { Array($0..<min($0 + columns, blocks.count)) }
        let order = Dictionary(spec.screens.enumerated().map { ($1.id, $0) }) { first, _ in first }
        // A step that does not go straight across to the next screen in its row runs in a lane under its row.
        var lanes = Array(repeating: 0, count: rows.count)
        for step in spec.steps {
            guard let from = order[step.from], let to = order[step.to] else { continue }
            if !(to == from + 1 && from / columns == to / columns) { lanes[from / columns] += 1 }
        }
        var origins = Array(repeating: [0.0, 0.0], count: blocks.count)
        var y = 0.0
        var width = 0.0
        for (number, row) in rows.enumerated() {
            var x = 0.0
            let top = row.map { blocks[$0].frameTop }.max() ?? 0
            for index in row {
                origins[index] = [x, y + top - blocks[index].frameTop]
                x += blocks[index].width + frameGap
            }
            width = max(width, x - frameGap)
            let height = row.map { origins[$0][1] - y + blocks[$0].height }.max() ?? 0
            y += height + rowGap + Double(lanes[number]) * (30 + 2 * lineHeight)
        }
        return (origins, width, y - rowGap, lanes)
    }

    public static func geometry(_ spec: Spec) -> CanvasObject.Geometry {
        let blocks = spec.screens.enumerated().map { block($1, number: $0 + 1) }
        guard !blocks.isEmpty else { return CanvasObject.Geometry(width: 0, height: 0, paths: [], captions: []) }
        let columns = (1...blocks.count).max { a, b in
            func fit(_ c: Int) -> Double {
                let placed = place(blocks, spec: spec, columns: c)
                return min(viewport.width / max(1, placed.width), viewport.height / max(1, placed.height))
            }
            let (fa, fb) = (fit(a), fit(b))
            return fa == fb ? a < b : fa < fb
        } ?? blocks.count
        let placed = place(blocks, spec: spec, columns: columns)
        var out = Layout()
        for (index, block) in blocks.enumerated() {
            out.append(block.layout, dx: placed.origins[index][0], dy: placed.origins[index][1])
        }

        // From the control used (else the frame's right side) to the next screen's top left.
        let order = Dictionary(spec.screens.enumerated().map { ($1.id, $0) }) { first, _ in first }
        var laneUsed = Array(repeating: 0, count: placed.lanes.count)
        for step in spec.steps {
            guard let fromIndex = order[step.from], let toIndex = order[step.to] else { continue }
            let from = blocks[fromIndex], to = blocks[toIndex]
            let fo = placed.origins[fromIndex], to0 = placed.origins[toIndex]
            let frameRight = fo[0] + from.frameX + frameWidth
            let start = anchor(step.part, in: from).map { [$0[0] + fo[0], $0[1] + fo[1]] }
                ?? [frameRight, fo[1] + from.frameTop + 40]
            let end = [to0[0] + to.frameX, to0[1] + to.frameTop + 22]
            let label = wrap(step.action, width: frameGap - 30)
            let row = fromIndex / columns
            if toIndex == fromIndex + 1, row == toIndex / columns {
                out.arrow([start, [frameRight + 12, start[1]], [end[0] - 12, end[1]], end])
                let midX = frameRight + frameGap / 2
                let labelTop = min(start[1], end[1]) - 10 - Double(label.count) * lineHeight
                for (number, text) in label.enumerated() {
                    out.caption(text, midX - textWidth(text) / 2, labelTop + Double(number) * lineHeight)
                }
            } else {
                let rowBottom = (0..<blocks.count).filter { $0 / columns == row }
                    .map { placed.origins[$0][1] + blocks[$0].height }.max() ?? start[1]
                let lane = rowBottom + 30 + Double(laneUsed[row]) * (30 + 2 * lineHeight)
                laneUsed[row] += 1
                let outX = frameRight + 16
                let inX = end[0] - 22
                out.arrow([start, [outX, start[1]], [outX, lane], [inX, lane], [inX, end[1]], end])
                let midX = (outX + inX) / 2
                for (number, text) in label.prefix(2).enumerated() {
                    out.caption(text, midX - textWidth(text) / 2, lane + 6 + Double(number) * lineHeight)
                }
            }
        }

        let xs = out.paths.flatMap { $0.map { $0[0] } } + out.captions.map(\.x)
        let ys = out.paths.flatMap { $0.map { $0[1] } } + out.captions.map(\.y)
        let minX = (xs.min() ?? 0) - 10, minY = (ys.min() ?? 0) - 10
        let paths = out.paths.map { $0.map { [$0[0] - minX, $0[1] - minY] } }
        let captions = out.captions.map { CanvasObject.Geometry.Caption($0.text, x: $0.x - minX, y: $0.y - minY) }
        let captionRight = captions.map { $0.x + textWidth($0.text) }.max() ?? 0
        let captionBottom = (captions.map(\.y).max() ?? 0) + lineHeight
        let width = max(paths.flatMap { $0.map { $0[0] } }.max() ?? 0, captionRight) + 10
        let height = max(paths.flatMap { $0.map { $0[1] } }.max() ?? 0, captionBottom) + 10
        return CanvasObject.Geometry(width: width, height: height, paths: paths, captions: captions)
    }

    public static func json(_ spec: Spec) -> String {
        let screens: [[String: Any]] = spec.screens.map { screen in
            ["id": screen.id, "title": screen.title, "parts": screen.parts.map { part -> [String: Any] in
                var out: [String: Any] = ["kind": part.kind.rawValue, "label": part.label]
                if let id = part.id { out["id"] = id }
                if !part.labels.isEmpty { out["labels"] = part.labels }
                if let note = part.note { out["note"] = note }
                if part.mark != .none { out["mark"] = part.mark.rawValue }
                if part.on { out["on"] = true }
                return out
            }]
        }
        let steps: [[String: Any]] = spec.steps.map { step in
            var out: [String: Any] = ["from": step.from, "to": step.to, "action": step.action]
            if let part = step.part { out["part"] = part }
            return out
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["screens": screens, "steps": steps],
                                                options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    public static func operation(_ spec: Spec, id: String) -> DrawOperation {
        var operation = DrawOperation(op: DrawOperation.geometry, id: id, look: DrawPlanner.sketchLook)
        operation.geometry = geometry(spec)
        return operation
    }
}
