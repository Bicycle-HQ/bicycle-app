import Base
import Foundation

// Render is exact: every element carries `customData: {id, kind, author}`. Lift is conventional:
// shapes with no convention are decoration. Wire keys match @excalidraw/excalidraw@0.18.1.

// MARK: - MappableElement (lift input)

/// Exactly the fields the lift reads; not the island's own decode type.
public struct MappableElement: Codable, Equatable, Sendable {
    public var id: String
    public var type: String
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var text: String?
    public var customData: CustomData?
    /// Pre-flattened; focus and gap are Excalidraw's concern.
    public var startBindingElementID: String?
    public var endBindingElementID: String?
    public var containerId: String?
    /// `[x, y]` relative to `x`/`y`. Read only by `WorkflowDrawing`.
    public var points: [[Double]]?

    public init(
        id: String,
        type: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        text: String? = nil,
        customData: CustomData? = nil,
        startBindingElementID: String? = nil,
        endBindingElementID: String? = nil,
        containerId: String? = nil,
        points: [[Double]]? = nil
    ) {
        self.points = points
        self.id = id
        self.type = type
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.text = text
        self.customData = customData
        self.startBindingElementID = startBindingElementID
        self.endBindingElementID = endBindingElementID
        self.containerId = containerId
    }

    /// An unrecognised `kind` lifts to `.unknown(raw:)`.
    public struct CustomData: Codable, Equatable, Sendable {
        public var id: String
        public var kind: String
        public var author: String
        /// The only place the parent chain survives the island round trip. Omitted from the wire when nil.
        public var parent: String?
        /// "token" on a token's chip and label, so the page can animate its moves. Omitted when nil.
        public var role: String?
        /// `"travel"`: the page shows a move of this element as a straight-line travel. Omitted
        /// from the wire when nil.
        public var motion: String?

        public init(id: String, kind: String, author: String, parent: String? = nil, role: String? = nil,
                    motion: String? = nil) {
            self.id = id
            self.kind = kind
            self.author = author
            self.parent = parent
            self.role = role
            self.motion = motion
        }
    }
}

// MARK: - ElementMapping

public enum ElementMapping {

    // MARK: Style tokens

    /// Names resolve to hex only here, from open-color (Excalidraw's palette). One-way: lift never maps hex back.
    public static let tokenColors: [String: String] = [
        "model": "#6741d9", // violet-9 — the agent's ink
        "user": "#1971c2", // blue-9 — the person's ink
        "good": "#2f9e44", // green-9
        "bad": "#e03131", // red-9
        "note": "#ffec99", // yellow-3 — sticky-note fill
        "neutral": "#868e96", // gray-6
        // The guide tour's palette (`DrawOperation.paint`).
        "clay": "#b4532a", // the person's side
        "clay-fill": "#fdebdc",
        "sky": "#1971c2", // Bicycle's side
        "sky-fill": "#e7f5ff",
        "paper": "#ffffff",
        "teal": "#0c8599",
        "teal-fill": "#c3fae8",
        "violet-fill": "#e5dbff",
        "green-fill": "#d3f9d8",
    ]

    public static let defaultStroke = "#1e1e1e"
    public static let defaultBackground = "transparent"

    /// Bound-label geometry: inset from the container's sides, and one line at fontSize 20 × lineHeight 1.25.
    public static let labelInset: Double = 8
    static let labelHeight: Double = 25
    static let labelFontSize: Double = 20
    /// Wider than any Latin lowercase, so another script is over-reserved, not clipped.
    static let labelFallbackAdvance: Double = 13

    /// Advances plus kerning from `ExcalifontMetrics`; matches canvas `measureText` to 0.05pt and stays deterministic.
    public static func labelWidth(_ line: String) -> Double {
        var units = 0
        var fallback = 0.0
        var previous: UInt32?
        for scalar in line.unicodeScalars {
            guard let advance = glyphAdvances[scalar.value] else {
                fallback += labelFallbackAdvance
                previous = nil
                continue
            }
            units += advance
            if let previous { units += kerningPairs[UInt64(previous) << 32 | UInt64(scalar.value)] ?? 0 }
            previous = scalar.value
        }
        return Double(units) * labelFontSize / Double(ExcalifontMetrics.unitsPerEm) + fallback
    }

    private static let glyphAdvances: [UInt32: Int] = {
        var out: [UInt32: Int] = [:]
        for entry in ExcalifontMetrics.advances.split(whereSeparator: \.isWhitespace) {
            let parts = entry.split(separator: ":")
            if parts.count == 2, let cp = UInt32(parts[0], radix: 16), let units = Int(parts[1]) { out[cp] = units }
        }
        return out
    }()

    private static let kerningPairs: [UInt64: Int] = {
        var out: [UInt64: Int] = [:]
        for entry in ExcalifontMetrics.kerning.split(whereSeparator: \.isWhitespace) {
            let parts = entry.split(separator: ":")
            let pair = parts.first?.split(separator: ",") ?? []
            if parts.count == 2, pair.count == 2, let a = UInt32(pair[0], radix: 16), let b = UInt32(pair[1], radix: 16),
               let units = Int(parts[1]) {
                out[UInt64(a) << 32 | UInt64(b)] = units
            }
        }
        return out
    }()

    /// Excalidraw 0.18.1 BOUND_TEXT_PADDING: text inset from a shape's edge, and the arrow mask beyond a label.
    static let boundTextPadding: Double = 5

    /// Excalidraw's bound-text width for a diamond: half the diamond, centred, less padding.
    /// Excalidraw re-wraps at this width on touch, so a tighter rule would not hold.
    static func diamondTextWidth(in width: Double) -> Double { (width / 2).rounded() - 2 * boundTextPadding }
    static func diamondTextHeight(in height: Double) -> Double { (height / 2).rounded() - 2 * boundTextPadding }

    /// Excalidraw's `computeContainerDimensionForBoundText`, with whole-point text sizes.
    static func diamondSize(holding size: BoardSize) -> BoardSize {
        BoardSize(width: 2 * (size.width.rounded(.up) + 2 * boundTextPadding),
               height: 2 * (size.height.rounded(.up) + 2 * boundTextPadding))
    }

    /// Every wrap budget comes from this, so it matches the width `boundText` caps a label at.
    static func maxLineWidth(forWidth width: Double) -> Double { width - 2 * labelInset }

    /// 164pt of Excalifont for the 180pt default node.
    public static let labelMaxLineWidth = maxLineWidth(forWidth: Double(LayoutMetrics.nodeSize.width))

    static let noteMaxLineWidth = maxLineWidth(forWidth: Double(LayoutMetrics.noteSize.width))

    /// Within 0.5pt of the line through the first and last point; render and router share this test.
    public static func isCollinear(_ points: [BoardPoint]) -> Bool {
        guard let a = points.first, let b = points.last else { return true }
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0 else { return points.allSatisfy { hypot($0.x - a.x, $0.y - a.y) <= 0.5 } }
        return points.allSatisfy { p in abs((b.x - a.x) * (a.y - p.y) - (a.x - p.x) * (b.y - a.y)) / length <= 0.5 }
    }

    /// Excalidraw 0.18.1's bound-label position, which ignores the label's x/y: the middle point
    /// for an odd count, else the middle of the middle segment.
    public static func boundLabelCenter(ofArrowPoints points: [BoardPoint]) -> BoardPoint {
        guard let first = points.first else { return .zero }
        if points.count % 2 == 1 { return points[points.count / 2] }
        guard points.count > 2 else {
            return BoardPoint(x: (first.x + points[1].x) / 2, y: (first.y + points[1].y) / 2)
        }
        let a = points[points.count / 2 - 1], b = points[points.count / 2]
        return BoardPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    /// Excalidraw recomputes focus and gap when an endpoint moves; render subtracts the same gap from each end.
    static let bindingFocus: Double = 0
    static let bindingGap: Double = 4

    // MARK: Rendered element (render output)

    /// A complete element, not a skeleton: a missing `opacity`, `strokeWidth` or `angle` is NaN in
    /// the renderer and the element never paints. `null` is written out, not omitted.
    public struct RenderedElement: Codable, Equatable, Sendable {
        public var id: String
        public var type: String
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
        public var strokeColor: String
        public var backgroundColor: String
        public var customData: MappableElement.CustomData
        public var text: String? = nil
        public var containerId: String? = nil
        public var boundElements: [BoundRef]? = nil
        public var points: [[Double]]? = nil
        public var startBinding: Binding? = nil
        public var endBinding: Binding? = nil

        // MARK: The fields Excalidraw's renderer reads
        // Defaults match what a person gets drawing the same shape by hand.

        public var angle: Double = 0
        public var opacity: Int = 100
        public var strokeWidth: Double = 2
        public var strokeStyle: String = "solid"
        public var fillStyle: String = "solid"
        /// 1 is Excalidraw's "artist" default.
        public var roughness: Int = 1
        public var groupIds: [String] = []
        public var frameId: String? = nil
        public var link: String? = nil
        public var locked: Bool = false
        /// Null: array order is the order; Excalidraw's `syncInvalidIndices` assigns indices on apply.
        public var index: String? = nil
        /// 3 (ADAPTIVE_RADIUS) for a rectangle, 2 (PROPORTIONAL_RADIUS) for an arrow, null for text.
        public var roundness: Roundness? = nil

        // Text extras (`ExcalidrawTextElement`), set only on text.
        public var fontSize: Int? = nil
        public var fontFamily: Int? = nil
        public var textAlign: String? = nil
        public var verticalAlign: String? = nil
        public var autoResize: Bool? = nil
        public var lineHeight: Double? = nil
        /// For a bound label, the pre-wrap text a person edits; `text` holds the wrapped lines. Nil means "use `text`".
        public var originalText: String? = nil

        // Arrow extras (`ExcalidrawArrowElement`), set only on arrows.
        public var startArrowhead: String? = nil
        public var endArrowhead: String? = nil
        public var elbowed: Bool? = nil
        public var lastCommittedPoint: [Double]? = nil

        /// Excalidraw computes `value`, so it is never emitted.
        public struct Roundness: Codable, Equatable, Sendable {
            public var type: Int
        }

        // MARK: Excalidraw's own bookkeeping fields
        // Without `version`, Excalidraw computes NaN on the next mutation and sends it back across the bridge.

        /// The document's `revision` is the app's version counter; see `updated`.
        public var version: Int = 1
        /// From the element id, never `hashValue`: Swift seeds hashing per process, and `pushScene` needs identical bytes.
        public var versionNonce: Int64 = 0
        /// Same derivation, different salt: a re-seeded shape would wobble on every re-render.
        public var seed: Int64 = 0
        /// From the object's `revision`, not the clock, so two renders of an unchanged document are byte-identical.
        public var updated: Int64 = 0
        public var isDeleted: Bool = false

        public struct BoundRef: Codable, Equatable, Sendable {
            public var id: String
            public var type: String
        }

        public struct Binding: Codable, Equatable, Sendable {
            public var elementId: String
            public var focus: Double
            public var gap: Double
        }

        public var mappable: MappableElement {
            MappableElement(
                id: id, type: type, x: x, y: y, width: width, height: height,
                text: text, customData: customData,
                startBindingElementID: startBinding?.elementId,
                endBindingElementID: endBinding?.elementId,
                containerId: containerId,
                points: points
            )
        }

        enum CodingKeys: String, CodingKey {
            case id, type, x, y, width, height, strokeColor, backgroundColor
            case customData, text, containerId, boundElements, points
            case startBinding, endBinding, version, versionNonce, seed
            case updated, isDeleted, angle, opacity, strokeWidth, strokeStyle
            case fillStyle, roughness, groupIds, frameId, link, locked, index
            case roundness, fontSize, fontFamily, textAlign, verticalAlign
            case autoResize, lineHeight, startArrowhead, endArrowhead, elbowed
            case originalText, lastCommittedPoint
        }

        /// Every base field is always written, `null` included. Per-type extras only on the type that has them.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(type, forKey: .type)
            try container.encode(x, forKey: .x)
            try container.encode(y, forKey: .y)
            try container.encode(width, forKey: .width)
            try container.encode(height, forKey: .height)
            try container.encode(angle, forKey: .angle)
            try container.encode(strokeColor, forKey: .strokeColor)
            try container.encode(backgroundColor, forKey: .backgroundColor)
            try container.encode(fillStyle, forKey: .fillStyle)
            try container.encode(strokeWidth, forKey: .strokeWidth)
            try container.encode(strokeStyle, forKey: .strokeStyle)
            try encodeOrNull(roundness, forKey: .roundness, into: &container)
            try container.encode(roughness, forKey: .roughness)
            try container.encode(opacity, forKey: .opacity)
            try container.encode(groupIds, forKey: .groupIds)
            try encodeOrNull(frameId, forKey: .frameId, into: &container)
            try encodeOrNull(index, forKey: .index, into: &container)
            try encodeOrNull(boundElements, forKey: .boundElements, into: &container)
            try container.encode(seed, forKey: .seed)
            try container.encode(version, forKey: .version)
            try container.encode(versionNonce, forKey: .versionNonce)
            try container.encode(isDeleted, forKey: .isDeleted)
            try container.encode(updated, forKey: .updated)
            try encodeOrNull(link, forKey: .link, into: &container)
            try container.encode(locked, forKey: .locked)
            try container.encode(customData, forKey: .customData)

            switch type {
            case "text":
                let content = text ?? ""
                try container.encode(content, forKey: .text)
                try container.encode(originalText ?? content, forKey: .originalText)
                try container.encode(fontSize ?? 20, forKey: .fontSize)
                try container.encode(fontFamily ?? 5, forKey: .fontFamily)
                try container.encode(textAlign ?? "center", forKey: .textAlign)
                try container.encode(verticalAlign ?? "middle", forKey: .verticalAlign)
                try container.encode(autoResize ?? true, forKey: .autoResize)
                try container.encode(lineHeight ?? 1.25, forKey: .lineHeight)
                try encodeOrNull(containerId, forKey: .containerId, into: &container)
            case "arrow", "line":
                try container.encode(points ?? [], forKey: .points)
                try encodeOrNull(lastCommittedPoint, forKey: .lastCommittedPoint, into: &container)
                try encodeOrNull(startBinding, forKey: .startBinding, into: &container)
                try encodeOrNull(endBinding, forKey: .endBinding, into: &container)
                try encodeOrNull(startArrowhead, forKey: .startArrowhead, into: &container)
                if type == "line" {
                    try encodeOrNull(endArrowhead, forKey: .endArrowhead, into: &container)
                } else {
                    try container.encode(endArrowhead ?? "arrow", forKey: .endArrowhead)
                }
                try container.encode(elbowed ?? false, forKey: .elbowed)
            default:
                break
            }
        }

        private func encodeOrNull<T: Encodable>(
            _ value: T?,
            forKey key: CodingKeys,
            into container: inout KeyedEncodingContainer<CodingKeys>
        ) throws {
            if let value {
                try container.encode(value, forKey: key)
            } else {
                try container.encodeNil(forKey: key)
            }
        }
    }

    // MARK: - Render

    /// A fixed instant: `updated` must be a pure function of the object's revision.
    static let updatedEpochMilliseconds: Int64 = 1_700_000_000_000

    /// djb2, stable across processes (see `versionNonce`). 32-bit and computed in `UInt32`, so wasm32 matches 64-bit.
    public static func stableDigest(_ text: String) -> Int64 {
        let digest = text.unicodeScalars.reduce(UInt32(5381)) { (33 &* $0) &+ $1.value }
        return Int64(digest)
    }

    public static func render(_ objects: [CanvasObject]) -> [RenderedElement] {
        // Pass 1: which arrows bind to which elements, so containers list them in `boundElements`.
        var arrowRefs: [String: [RenderedElement.BoundRef]] = [:]
        for object in objects where object.kind == .edge {
            guard let edge = object.edge else { continue }
            let ref = RenderedElement.BoundRef(id: object.id, type: "arrow")
            arrowRefs[edge.from, default: []].append(ref)
            arrowRefs[edge.to, default: []].append(ref)
        }

        // Pass 1b: an edge's own frame is never laid out, so its geometry comes from its endpoints' frames.
        var framesByID: [String: BoardRect] = [:]
        for object in objects where object.kind != .edge {
            framesByID[object.id] = object.frame
        }

        // Pass 1c: a node with children draws its label in the top band. A note sits beside its node, not inside it.
        let nodeIDs = Set(objects.filter { $0.kind == .node }.map(\.id))
        var hasChildren = Set<String>()
        for object in objects where object.kind != .note {
            guard let parent = object.parentID, parent != object.id, nodeIDs.contains(parent) else { continue }
            hasChildren.insert(parent)
        }

        // Pass 1d: every edge's path and label box, routed around boxes.
        let routes = EdgeRouter.route(objects, framesByID: framesByID)

        var out: [RenderedElement] = []
        for object in objects {
            let isToken = object.kind == .node && object.style.shape == DrawPlanner.tokenShape
            let identity = MappableElement.CustomData(
                id: object.id,
                kind: wireName(of: object.kind),
                author: object.author.rawValue,
                parent: object.parentID,
                role: object.style.geometry?.dot == true ? "plot-point" : isToken ? DrawPlanner.tokenShape
                    : object.kind == .node && ([DrawPlanner.codeLineShape, DrawPlanner.codeBlockShape]
                        .contains(object.style.shape) || object.style.shape.map(DrawPlanner.tableShapes.contains) == true)
                        ? object.style.shape : elementRoleByID(object.id)
            )
            let frame = object.frame

            switch object.kind {
            case .node, .note:
                if let role = object.style.shape, DrawPlanner.tableTextShapes.contains(role) {
                    // Excalidraw deletes empty text; a transparent cell keeps the cell's identity for later values.
                    if object.label?.isEmpty != false {
                        var empty = RenderedElement(id: object.id, type: "rectangle", x: frame.minX, y: frame.minY,
                                                    width: frame.width, height: frame.height,
                                                    strokeColor: "transparent", backgroundColor: "transparent", customData: identity)
                        empty.roughness = 0
                        out.append(empty)
                        continue
                    }
                    var text = RenderedElement(id: object.id, type: "text", x: frame.minX, y: frame.minY,
                                               width: frame.width, height: frame.height,
                                               strokeColor: resolve(object.style.text, fallback: defaultStroke),
                                               backgroundColor: "transparent", customData: identity, text: object.label ?? "")
                    text.fontFamily = 3
                    text.textAlign = "left"; text.verticalAlign = "top"
                    out.append(text)
                    continue
                }
                if let geometry = object.style.geometry {
                    // One transparent stamped frame owns every stroke and caption; auxiliary ink is never lifted.
                    var box = RenderedElement(id: object.id, type: "rectangle", x: frame.minX, y: frame.minY,
                                              width: frame.width, height: frame.height, strokeColor: "transparent",
                                              backgroundColor: "transparent", customData: identity,
                                              boundElements: object.label == nil ? nil : [.init(id: labelID(for: object.id), type: "text")])
                    box.roughness = 0
                    out.append(box)
                    let sketch = object.style.marker == DrawPlanner.sketchLook
                    for (index, path) in geometry.paths.enumerated() where path.count >= 2 {
                        let points = path.filter { $0.count == 2 && $0.allSatisfy(\.isFinite) }
                        guard points.count >= 2 else { continue }
                        let first = points[0]
                        var line = RenderedElement(id: object.id + "/geometry_\(index)", type: "line",
                                                   x: frame.minX + first[0], y: frame.minY + first[1],
                                                   width: (points.map { $0[0] }.max() ?? 0) - (points.map { $0[0] }.min() ?? 0),
                                                   height: (points.map { $0[1] }.max() ?? 0) - (points.map { $0[1] }.min() ?? 0),
                                                   strokeColor: sketch ? defaultStroke
                                                       : object.style.shape == DrawPlanner.tableFrameShape ? "#d8dee4"
                                                       : resolve(index == 0 ? "neutral" : "model", fallback: defaultStroke),
                                                   backgroundColor: "transparent", customData: identity,
                                                   points: points.map { [$0[0] - first[0], $0[1] - first[1]] })
                        line.roughness = sketch ? 1 : 0
                        // 2 px read as faint grey; 3 px reads on both themes.
                        if sketch { line.strokeWidth = 3 }
                        out.append(line)
                    }
                    if geometry.dot {
                        var dot = RenderedElement(id: object.id + "/geometry_dot", type: "ellipse",
                                                  x: frame.minX + 2, y: frame.midY - 8, width: 16, height: 16,
                                                  strokeColor: resolve(object.style.stroke ?? "model", fallback: defaultStroke),
                                                  backgroundColor: resolve(object.style.fill ?? "model", fallback: defaultStroke),
                                                  customData: identity)
                        dot.roughness = 0
                        out.append(dot)
                    }
                    if let label = object.label {
                        var labelText = boundText(label, container: object, identity: identity, inLabelBand: !geometry.dot)
                        if geometry.dot {
                            labelText.x = frame.minX + 28; labelText.y = frame.minY
                            labelText.width = frame.width - 28; labelText.height = frame.height
                            labelText.textAlign = "left"
                        }
                        out.append(labelText)
                    }
                    for (index, caption) in geometry.captions.enumerated() {
                        var label = RenderedElement(id: object.id + "/geometry_caption_\(index)", type: "text",
                                                    x: frame.minX + caption.x, y: frame.minY + caption.y,
                                                    width: max(30, Double(caption.text.count) * 12), height: 25,
                                                    strokeColor: defaultStroke, backgroundColor: "transparent",
                                                    customData: identity, text: caption.text)
                        label.textAlign = "left"
                        out.append(label)
                    }
                    continue
                }
                let fallbackFill = object.kind == .note
                    ? tokenColors["note"]! : defaultBackground
                var refs: [RenderedElement.BoundRef] = []
                if object.label != nil {
                    refs.append(.init(id: labelID(for: object.id), type: "text"))
                }
                refs.append(contentsOf: arrowRefs[object.id] ?? [])
                // The lift reads a decision back by its stamp, not its type.
                let isDecision = object.kind == .node && object.style.shape == DrawPlanner.decisionShape
                var shape = RenderedElement(
                    id: object.id,
                    type: isDecision ? "diamond"
                        : isToken || (object.kind == .node && object.style.shape == DrawPlanner.itemShape) ? "ellipse"
                        : "rectangle",
                    x: frame.origin.x, y: frame.origin.y,
                    width: frame.width, height: frame.height,
                    strokeColor: object.style.shape == DrawPlanner.tableRowShape ? "transparent"
                        : resolve(object.style.stroke, fallback: defaultStroke),
                    backgroundColor: object.style.shape == DrawPlanner.tableRowShape && object.style.fill == "note"
                        ? "#fff5cc" : resolve(object.style.fill, fallback: fallbackFill),
                    customData: identity,
                    boundElements: refs.isEmpty ? nil : refs
                )
                if object.style.marker == DrawPlanner.unverifiedMarker { shape.strokeStyle = "dashed" }
                if object.style.marker == DrawPlanner.cleanLook { shape.roughness = 0 }
                if object.style.marker == DrawPlanner.sketchLook { shape.roughness = 2 }
                out.append(shape)
                if let label = object.label {
                    // A walk box keeps its label in the band, so it never jumps onto the slots when the box empties.
                    let walkBox = object.kind == .node && object.style.shape == DrawPlanner.containerShape
                        && object.frame.height > LayoutMetrics.nodeSize.height
                    out.append(boundText(label, container: object, identity: identity,
                                         inLabelBand: hasChildren.contains(object.id) || walkBox))
                }
                // Drawn after the note, so the note's rectangle is the first element with its stamp. Lift skips it.
                if object.kind == .note, let parent = object.parentID, nodeIDs.contains(parent),
                   let anchor = framesByID[parent], anchor != .zero, frame != .zero,
                   let path = noteConnector(from: anchor, to: frame, note: object.id, parent: parent,
                                            objects: objects) {
                    let start = path[0]
                    let xs = path.map(\.x), ys = path.map(\.y)
                    var line = RenderedElement(
                        id: connectorID(for: object.id), type: "line",
                        x: start.x, y: start.y,
                        width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0),
                        strokeColor: tokenColors["neutral"]!,
                        backgroundColor: defaultBackground,
                        customData: identity,
                        points: path.map { [$0.x - start.x, $0.y - start.y] }
                    )
                    line.strokeWidth = 1
                    out.append(line)
                }

            case .edge:
                guard let edge = object.edge else { continue }
                var refs: [RenderedElement.BoundRef] = []
                if edge.drawnLabel != nil {
                    refs.append(.init(id: labelID(for: object.id), type: "text"))
                }
                let points: [BoardPoint]
                if let route = routes.paths[object.id] {
                    points = route
                } else {
                    let (start, end) = edgeEndpoints(
                        from: edge.from, to: edge.to,
                        fallbackFrame: frame, framesByID: framesByID
                    )
                    // Unrouted: a label still needs an odd point count, so the midpoint becomes the middle point.
                    points = edge.drawnLabel == nil
                        ? [start, end]
                        : [start, BoardPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), end]
                }
                let start = points[0]
                let xs = points.map(\.x), ys = points.map(\.y)
                out.append(RenderedElement(
                    id: object.id, type: "arrow",
                    x: start.x, y: start.y,
                    width: (xs.max() ?? 0) - (xs.min() ?? 0), height: (ys.max() ?? 0) - (ys.min() ?? 0),
                    strokeColor: resolve(object.style.stroke, fallback: defaultStroke),
                    backgroundColor: defaultBackground,
                    customData: identity,
                    boundElements: refs.isEmpty ? nil : refs,
                    points: points.map { [$0.x - start.x, $0.y - start.y] },
                    startBinding: .init(elementId: edge.from, focus: bindingFocus, gap: bindingGap),
                    endBinding: .init(elementId: edge.to, focus: bindingFocus, gap: bindingGap)
                ))
                if let label = edge.drawnLabel {
                    let box = EdgeRouter.labelBox(label, centeredOn: boundLabelCenter(ofArrowPoints: points))
                    out.append(edgeLabelText(
                        label, edgeID: object.id, box: box,
                        identity: identity,
                        strokeColor: resolve(object.style.text, fallback: defaultStroke)
                    ))
                }

            case .text:
                out.append(RenderedElement(
                    id: object.id, type: "text",
                    x: frame.origin.x, y: frame.origin.y,
                    width: frame.width, height: frame.height,
                    strokeColor: resolve(object.style.text, fallback: defaultStroke),
                    backgroundColor: defaultBackground,
                    customData: identity,
                    text: object.label ?? ""
                ))

            case .group, .island, .unknown:
                continue
            }
        }

        var revisions: [String: Int] = [:]
        var styles: [String: CanvasObject.Style] = [:]
        for object in objects {
            revisions[object.id] = object.revision
            styles[object.id] = object.style
        }
        return out.map { element in
            var stamped = element
            // `fade` and walk travel apply to every element an object draws.
            if let style = styles[element.customData.id] {
                if let opacity = style.opacity { stamped.opacity = max(0, min(100, opacity)) }
                if let motion = style.motion { stamped.customData.motion = motion }
            }
            stamped.version = 1
            stamped.versionNonce = stableDigest(element.id)
            stamped.seed = stableDigest(element.id + "#seed")
            stamped.updated = updatedEpochMilliseconds + Int64(revisions[element.customData.id] ?? 0)
            stamped.isDeleted = false
            switch stamped.type {
            case "rectangle":
                // ROUNDNESS.ADAPTIVE_RADIUS, the rectangle tool's default.
                stamped.roundness = .init(type: 3)
            case "diamond":
                // ROUNDNESS.PROPORTIONAL_RADIUS, the diamond tool's default.
                stamped.roundness = .init(type: 2)
            case "arrow":
                // Only straight arrows are rounded: Excalidraw curves a routed four-point arrow into a hook on short segments.
                let points = (stamped.points ?? []).map { BoardPoint(x: $0[0], y: $0[1]) }
                stamped.roundness = isCollinear(points) ? .init(type: 2) : nil
                stamped.startArrowhead = nil
                stamped.endArrowhead = "arrow"
                stamped.elbowed = false
            case "line":
                stamped.roundness = nil
                stamped.startArrowhead = nil
                stamped.endArrowhead = nil
                stamped.elbowed = false
            case "text":
                stamped.roundness = nil
                stamped.fontSize = 20
                // FONT_FAMILY.Excalifont, Excalidraw 0.18.1's default; the island bundles it.
                stamped.fontFamily = element.fontFamily ?? 5
                stamped.textAlign = element.textAlign ?? "center"
                stamped.verticalAlign = element.verticalAlign ?? "middle"
                // Bound text keeps the width this mapping computed; autoResize would re-measure and undo the wrap.
                stamped.autoResize = stamped.containerId == nil
                    && !(element.customData.role.map(DrawPlanner.tableTextShapes.contains) ?? false)
                stamped.lineHeight = 1.25
            default:
                break
            }
            return stamped
        }
    }

    public static func resolve(_ token: String?, fallback: String) -> String {
        guard let token else { return fallback }
        return tokenColors[token] ?? fallback
    }

    /// Stable across re-renders, or Excalidraw sees a new element each time.
    private static func labelID(for objectID: String) -> String {
        "\(objectID)/label"
    }

    /// The line from a note's node to the note: straight if it crosses no other box, else an elbow
    /// that crosses none, else no line.
    static func noteConnector(from anchor: BoardRect, to note: BoardRect, note noteID: String, parent: String,
                              objects: [CanvasObject]) -> [BoardPoint]? {
        let others = objects
            .filter { ($0.kind == .node || $0.kind == .note) && !$0.hidden && $0.frame != .zero
                && $0.id != noteID && $0.id != parent
                && !$0.frame.contains(anchor) && !$0.frame.contains(note) }
            .map { $0.frame.insetBy(dx: 2, dy: 2) }
        let (start, end) = boundaryEndpoints(from: anchor, to: note, gap: 0)
        if EdgeRouter.crossingCount([start, end], others) == 0 { return [start, end] }
        let elbows: [[BoardPoint]] = [
            [BoardPoint(x: anchor.maxX, y: anchor.midY), BoardPoint(x: note.midX, y: anchor.midY),
             BoardPoint(x: note.midX, y: note.midY < anchor.midY ? note.maxY : note.minY)],
            [BoardPoint(x: anchor.midX, y: note.midY < anchor.midY ? anchor.minY : anchor.maxY),
             BoardPoint(x: anchor.midX, y: note.midY), BoardPoint(x: note.midX < anchor.midX ? note.maxX : note.minX, y: note.midY)],
        ]
        for path in elbows where EdgeRouter.crossingCount(path, others) == 0 { return path }
        return nil
    }

    public static let connectorSuffix = "/connector"
    static func connectorID(for noteID: String) -> String { noteID + connectorSuffix }

    /// Wrapped and sized to its lines; `autoResize: false` stops Excalidraw re-measuring. A
    /// container's label goes top-aligned in its label band, clear of the children.
    private static func boundText(
        _ label: String,
        container: CanvasObject,
        identity: MappableElement.CustomData,
        inLabelBand: Bool = false
    ) -> RenderedElement {
        let frame = container.frame
        // Excalidraw's Cascadia is font family 3.
        if container.kind == .node, container.style.shape == DrawPlanner.codeLineShape {
            var text = RenderedElement(
                id: labelID(for: container.id), type: "text",
                x: frame.origin.x + labelInset, y: frame.origin.y + (frame.height - labelHeight) / 2,
                width: max(frame.width - 2 * labelInset, 1), height: labelHeight,
                strokeColor: resolve(container.style.text, fallback: defaultStroke),
                backgroundColor: defaultBackground,
                customData: identity,
                text: label,
                containerId: container.id,
                originalText: label
            )
            text.fontFamily = 3
            text.textAlign = "left"
            return text
        }
        // A container's label stays on the band's budget: `labelBand` is sized from it.
        let isDiamond = !inLabelBand && container.style.shape == DrawPlanner.decisionShape
            && container.kind == .node
        let available = isDiamond ? diamondTextWidth(in: frame.width)
            : container.style.shape == DrawPlanner.itemShape ? itemTextWidth(in: frame.width)
            : frame.width - 2 * labelInset
        // A label in the band wraps to the box's own width.
        let compact = container.style.shape == DrawPlanner.itemShape
        let lines = compact ? wrapCompactLabel(label, maxWidth: max(available, 1))
            : isDiamond ? wrapLabel(label, maxWidth: available)
            : inLabelBand ? wrapLabel(label, maxWidth: max(min(available, labelMaxLineWidth), 1))
            : wrapLabel(label, for: container.kind)
        let longestLine = lines.map(labelWidth).max() ?? 0
        let wrapped = lines.joined(separator: "\n")
        let width = max(min(available, longestLine), 0)
        let height = Double(lines.count) * labelHeight
        return RenderedElement(
            id: labelID(for: container.id), type: "text",
            x: frame.origin.x + (frame.width - width) / 2,
            y: inLabelBand
                ? frame.origin.y + boundTextPadding
                : frame.origin.y + (frame.height - height) / 2,
            width: width,
            height: height,
            strokeColor: resolve(container.style.text, fallback: defaultStroke),
            backgroundColor: defaultBackground,
            customData: identity,
            text: wrapped,
            containerId: container.id,
            verticalAlign: inLabelBand ? "top" : nil,
            originalText: label
        )
    }

    /// Excalidraw centres this element on the arrow's middle point; the x/y written here match so a
    /// stored scene reads true.
    private static func edgeLabelText(
        _ label: String,
        edgeID: String,
        box: BoardRect,
        identity: MappableElement.CustomData,
        strokeColor: String
    ) -> RenderedElement {
        RenderedElement(
            id: labelID(for: edgeID), type: "text",
            x: box.minX,
            y: box.minY,
            width: box.width,
            height: box.height,
            strokeColor: strokeColor,
            backgroundColor: defaultBackground,
            customData: identity,
            text: label,
            containerId: edgeID,
            originalText: label
        )
    }

    /// A word wider than the budget stays whole on its own line, never cut mid-word.
    static func wrapLabel(_ text: String, maxWidth: Double = labelMaxLineWidth) -> [String] {
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [text] }
        var lines: [String] = []
        var current = ""
        for word in words {
            if current.isEmpty {
                current = word
            } else if labelWidth(current + " " + word) <= maxWidth {
                current += " " + word
            } else {
                lines.append(current)
                current = word
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    static func itemTextWidth(in diameter: Double) -> Double {
        max(1, diameter / sqrt(2) - 2 * labelInset)
    }

    /// Splits an overlong token locally; `originalText` keeps the exact value.
    static func wrapCompactLabel(_ text: String, maxWidth: Double) -> [String] {
        text.components(separatedBy: "\n").flatMap { paragraph in
            wrapLabel(paragraph, maxWidth: maxWidth).flatMap { line -> [String] in
                guard labelWidth(line) > maxWidth else { return [line] }
                var rows: [String] = [], current = ""
                for character in line {
                    if !current.isEmpty, labelWidth(current + String(character)) > maxWidth {
                        rows.append(current); current = ""
                    }
                    current.append(character)
                }
                if !current.isEmpty { rows.append(current) }
                return rows
            }
        }
    }

    /// `LayoutMetrics.noteSize` sizes a note from this same wrap.
    static func wrapLabel(_ text: String, for kind: CanvasObject.Kind) -> [String] {
        wrapLabel(text, maxWidth: kind == .note ? noteMaxLineWidth : labelMaxLineWidth)
    }

    /// Pulled back by `bindingGap`. A self-edge collapses to the centre; a missing endpoint frame
    /// falls back to the edge's stored frame, never NaN.
    private static func edgeEndpoints(
        from fromID: String, to toID: String,
        fallbackFrame: BoardRect, framesByID: [String: BoardRect]
    ) -> (start: BoardPoint, end: BoardPoint) {
        let fallbackCenter = BoardPoint(x: fallbackFrame.midX, y: fallbackFrame.midY)
        if fromID == toID {
            let frame = framesByID[fromID] ?? fallbackFrame
            let center = BoardPoint(x: frame.midX, y: frame.midY)
            return (center, center)
        }
        let fromFrame = framesByID[fromID] ?? BoardRect(origin: fallbackCenter, size: .zero)
        let toFrame = framesByID[toID] ?? BoardRect(origin: fallbackCenter, size: .zero)
        return boundaryEndpoints(from: fromFrame, to: toFrame, gap: bindingGap)
    }

    static func boundaryEndpoints(
        from fromFrame: BoardRect, to toFrame: BoardRect, gap: Double
    ) -> (start: BoardPoint, end: BoardPoint) {
        let a = BoardPoint(x: fromFrame.midX, y: fromFrame.midY)
        let b = BoardPoint(x: toFrame.midX, y: toFrame.midY)
        let dx = b.x - a.x
        let dy = b.y - a.y
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance > 0 else { return (a, b) }
        let ux = dx / distance
        let uy = dy / distance
        let startBoundary = boundaryPoint(
            center: a, halfWidth: fromFrame.width / 2, halfHeight: fromFrame.height / 2, ux: ux, uy: uy
        )
        let endBoundary = boundaryPoint(
            center: b, halfWidth: toFrame.width / 2, halfHeight: toFrame.height / 2, ux: -ux, uy: -uy
        )
        let start = BoardPoint(x: startBoundary.x + gap * ux, y: startBoundary.y + gap * uy)
        let end = BoardPoint(x: endBoundary.x - gap * ux, y: endBoundary.y - gap * uy)
        return (start, end)
    }

    /// A zero-size frame returns `center`, which covers the missing-frame fallback.
    private static func boundaryPoint(
        center: BoardPoint, halfWidth: Double, halfHeight: Double, ux: Double, uy: Double
    ) -> BoardPoint {
        guard halfWidth > 0 || halfHeight > 0 else { return center }
        let tx = ux == 0 ? Double.infinity : halfWidth / abs(ux)
        let ty = uy == 0 ? Double.infinity : halfHeight / abs(uy)
        let t = min(tx, ty)
        return BoardPoint(x: center.x + t * ux, y: center.y + t * uy)
    }

    // MARK: - Lift

    /// Nothing in a scene is a lift error; the caller merges objects, applies labels and journals decorations.
    public struct LiftResult: Equatable, Sendable {
        /// Revision is always 0; `CanvasDocument` manages revisions.
        public var objects: [CanvasObject]
        /// A standalone text object's content arrives as the object itself, not here.
        public var labels: [String: String]
        public var decorations: [String]

        public init(objects: [CanvasObject], labels: [String: String], decorations: [String]) {
            self.objects = objects
            self.labels = labels
            self.decorations = decorations
        }
    }

    /// Per element: bound text → its container's label; `customData` → the named object; arrow with
    /// both bindings → edge; unknown rectangle or ellipse → user node; else decoration.
    public static func lift(_ elements: [MappableElement]) -> LiftResult {
        var objects: [CanvasObject] = []
        var labels: [String: String] = [:]
        var decorations: [String] = []
        var liftedIndex: [String: Int] = [:]

        var arrows: [MappableElement] = []
        var boundTexts: [MappableElement] = []

        // Pass 1: shapes. Arrows and bound texts resolve through them.
        for element in elements {
            // A note's connector is not an object; its stamp names the note.
            if element.id.hasSuffix(connectorSuffix), element.customData != nil { continue }
            if element.id.contains("/geometry_"), element.customData != nil { continue }
            if element.containerId != nil, element.type == "text" {
                boundTexts.append(element)
                continue
            }
            if element.type == "arrow" {
                arrows.append(element)
                continue
            }
            if let stamp = element.customData {
                let kind = kindFromWire(stamp.kind)
                if kind == .edge {
                    // An edge stamp on a non-arrow names an object this element cannot draw.
                    decorations.append(element.id)
                    continue
                }
                liftedIndex[element.id] = objects.count
                objects.append(CanvasObject(
                    id: stamp.id, kind: kind,
                    frame: frame(of: element),
                    label: element.type == "text" ? element.text : nil,
                    revision: 0,
                    author: CanvasObject.Author(rawValue: stamp.author) ?? .user,
                    parentID: stamp.parent
                ))
                continue
            }
            switch element.type {
            case "rectangle", "ellipse":
                liftedIndex[element.id] = objects.count
                objects.append(CanvasObject(
                    id: mintedID(for: element.id), kind: .node,
                    frame: frame(of: element),
                    revision: 0, author: .user
                ))
            default:
                decorations.append(element.id)
            }
        }

        for arrow in arrows {
            guard
                let fromElement = arrow.startBindingElementID,
                let toElement = arrow.endBindingElementID,
                let fromIndex = liftedIndex[fromElement],
                let toIndex = liftedIndex[toElement]
            else {
                decorations.append(arrow.id)
                continue
            }
            let stamp = arrow.customData
            liftedIndex[arrow.id] = objects.count
            objects.append(CanvasObject(
                id: stamp?.id ?? mintedID(for: arrow.id), kind: .edge,
                frame: frame(of: arrow),
                revision: 0,
                author: stamp.flatMap { CanvasObject.Author(rawValue: $0.author) } ?? .user,
                parentID: stamp?.parent,
                edge: CanvasObject.EdgePayload(
                    from: objects[fromIndex].id,
                    to: objects[toIndex].id
                )
            ))
        }

        for text in boundTexts {
            guard
                let containerID = text.containerId,
                let index = liftedIndex[containerID]
            else {
                decorations.append(text.id)
                continue
            }
            let value = text.text ?? ""
            labels[objects[index].id] = value
            if objects[index].kind == .edge {
                objects[index].edge?.edgeLabel = value
            } else {
                objects[index].label = value
            }
        }

        return LiftResult(objects: objects, labels: labels, decorations: decorations)
    }

    /// Prefixed so it never collides with an app id; derived, so lifting twice names the same object.
    public static func mintedID(for elementID: String) -> String {
        "user-\(elementID)"
    }

    private static func frame(of element: MappableElement) -> BoardRect {
        BoardRect(x: element.x, y: element.y, width: element.width, height: element.height)
    }

    // MARK: - Kind wire names

    /// Restates `CanvasObject.Kind`'s private Codable names; `ElementMappingTests` pins that they agree.
    private static func wireName(of kind: CanvasObject.Kind) -> String {
        switch kind {
        case .node: "node"
        case .edge: "edge"
        case .group: "group"
        case .note: "note"
        case .text: "text"
        case .island: "island"
        case let .unknown(raw): raw
        }
    }

    private static func kindFromWire(_ raw: String) -> CanvasObject.Kind {
        switch raw {
        case "node": .node
        case "edge": .edge
        case "group": .group
        case "note": .note
        case "text": .text
        case "island": .island
        default: .unknown(raw: raw)
        }
    }
}

/// What-if ghost (`alt_…`), item readout badge (`…_ro`), legend. A drawn id's "d1a2b_" prefix is ignored.
func elementRoleByID(_ id: String) -> String? {
    let parts = id.split(separator: "_", maxSplits: 1)
    let bare = parts.count == 2 && parts[0].count == 5 && parts[0].first == "d"
        && parts[0].dropFirst().allSatisfy(\.isHexDigit) ? String(parts[1]) : id
    if bare.hasPrefix("alt_") { return "contrast" }
    if bare.hasSuffix("_ro") { return "readout" }
    if bare.hasPrefix("legend") { return "legend" }
    return nil
}
