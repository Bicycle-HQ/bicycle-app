import Foundation

/// One instruction from the model's `draw` tool, decoded per element so one bad operation never loses the rest.
public struct DrawOperation: Codable, Equatable, Sendable {
    public static let createNode = "create_node"
    public static let connect = "connect"
    public static let annotate = "annotate"
    public static let delete = "delete"
    public static let clear = "clear"
    /// Draws what the code graph says is inside the node, nested in it; Swift supplies the content, not the model.
    public static let expand = "expand"
    /// Hides everything inside the node without deleting it, so `expand` shows the same children with the same ids.
    public static let collapse = "collapse"
    /// Collaboration model only.
    public static let update = "update"
    /// Moves an element to a point, into a container (`into`), or beside another (`nextTo`, `below`). Collaboration model only.
    public static let move = "move"
    /// Sets a `WalkStyle` state. Collaboration model only.
    public static let restyle = "restyle"
    /// Token colours (`stroke`, `fill`, `textColor`) and a `look` marker. App-scripted drawings only.
    public static let paint = "paint"
    /// A code frame (`label` = language), one row per line, beside `nextTo`'s drawing. Collaboration model only.
    public static let code = "create_code"
    /// Sets how opaque an element draws (`opacity`, 0…1). Collaboration model only.
    public static let fade = "fade"
    /// Compiler-only mathematical strokes and moving markers.
    public static let geometry = "create_geometry"
    /// Compiler-only structured table; independent of code blocks.
    public static let table = "create_table"

    public var geometry: CanvasObject.Geometry?
    public var table: CanvasTable?
    public var op: String
    public var id: String?
    public var label: String?
    /// `"node"` (default) or `"note"`; the collaboration model also sends `"decision"` (diamond), `"action"`, `"end"`.
    public var kind: String?
    public var parent: String?
    public var from: String?
    public var to: String?
    public var text: String?
    /// `move` only; the one place geometry reaches an operation.
    public var x: Double?
    public var y: Double?
    public var into: String?
    public var nextTo: String?
    public var below: String?
    /// `move` only: the container member to go just before.
    public var before: String?
    /// `restyle` only: a `WalkStyle` name.
    public var style: String?
    /// `paint` only: colour token names and a `look` marker (`DrawPlanner.cleanLook`/`sketchLook`).
    public var stroke: String?
    public var fill: String?
    public var textColor: String?
    public var look: String?
    /// `fade` only: 0 (gone) … 1 (fully opaque).
    public var opacity: Double?
    /// `move` only: `true` shows the element travelling to its new place.
    public var travel: Bool?

    public init(op: String, id: String? = nil, label: String? = nil, kind: String? = nil,
                parent: String? = nil, from: String? = nil, to: String? = nil, text: String? = nil,
                x: Double? = nil, y: Double? = nil, into: String? = nil, nextTo: String? = nil,
                below: String? = nil, style: String? = nil, stroke: String? = nil, fill: String? = nil,
                textColor: String? = nil, look: String? = nil) {
        self.op = op; self.id = id; self.label = label; self.kind = kind
        self.parent = parent; self.from = from; self.to = to; self.text = text
        self.x = x; self.y = y; self.into = into; self.nextTo = nextTo; self.below = below; self.style = style
        self.stroke = stroke; self.fill = fill; self.textColor = textColor; self.look = look
    }
}

/// Walk states (current, queued, visited). The model names a state; this is the one place it becomes colours.
public enum WalkStyle: String, CaseIterable, Sendable {
    case normal, current, queued, visited

    public var stroke: String? {
        switch self {
        case .normal: nil
        case .current: "model"
        case .queued: "neutral"
        case .visited: "good"
        }
    }

    /// `nil` when the colours are not a walk state.
    public init?(style: CanvasObject.Style) {
        guard let match = Self.allCases.first(where: { $0.stroke == style.stroke && $0.fill == style.fill })
        else { return nil }
        self = match
    }

    public var fill: String? {
        switch self {
        case .current: "note"
        case .normal, .queued, .visited: nil
        }
    }
}
