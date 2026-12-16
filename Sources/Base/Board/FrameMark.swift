import Foundation

// While a Loop walk is paused, the voice answers on that frame and the island rings the cued parts.
// Wire format: `web/openui-island/src/frame-marks.js`.

/// The page drops it when the Loop is not on `frame`.
public struct FrameMark: Sendable, Equatable, Codable {
    /// The page only logs it.
    public enum Lifetime: String, Sendable, Equatable, Codable {
        /// A paused walk that goes on by itself after the answer.
        case untilResume
        /// Any other walk: the next reply clears it.
        case untilNextReply
    }

    public var statementID: String
    /// 0-based, the same count as `setFrame`'s `index`.
    public var frame: Int
    /// FlowNode ids or Sequence participant names (the `litNodes` vocabulary).
    public var nodes: [String]
    /// `"from>to"` pairs (the `litEdges` vocabulary).
    public var edges: [String]
    /// Readout part names (`queue` in `"queue: B, C · visited: A"`).
    public var readouts: [String]
    public var carries: Bool
    /// Only `answer` exists.
    public var style: String
    /// A chip beside the first element of this message, 1–40 characters.
    public var label: String?
    public var lifetime: Lifetime
    /// Joins the mark already on that Loop and frame instead of replacing it.
    public var adds: Bool

    public init(statementID: String, frame: Int, nodes: [String] = [], edges: [String] = [],
                readouts: [String] = [], carries: Bool = false, style: String = "answer", label: String? = nil,
                lifetime: Lifetime = .untilNextReply, adds: Bool = false) {
        self.statementID = statementID
        self.frame = frame
        self.nodes = nodes
        self.edges = edges
        self.readouts = readouts
        self.carries = carries
        self.style = style
        self.label = label
        self.lifetime = lifetime
        self.adds = adds
    }
}

/// One Loop-frame element as an `Address` part: `<statement>@<frame>@<r|n>@<kind>:<id>` (`lp@2@r@n:C`). The cue path
/// carries only an `Address`, so frame and lifetime travel in the part.
public struct FrameMarkPart: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case node = "n"
        case edge = "e"
        case readout = "r"
        case carries = "c"
    }

    public var statement: String
    public var frame: Int
    public var lifetime: FrameMark.Lifetime
    public var kind: Kind
    /// Empty for `carries`.
    public var id: String

    public init(statement: String, frame: Int, lifetime: FrameMark.Lifetime, kind: Kind, id: String) {
        self.statement = statement
        self.frame = frame
        self.lifetime = lifetime
        self.kind = kind
        self.id = id
    }

    public var part: String {
        "\(statement)@\(frame)@\(lifetime == .untilResume ? "r" : "n")@\(kind.rawValue):\(id)"
    }

    /// `nil` for any part not written by `part`.
    public init?(part: String) {
        let fields = part.split(separator: "@", maxSplits: 3, omittingEmptySubsequences: false)
        guard fields.count == 4, !fields[0].isEmpty, let frame = Int(fields[1]), frame >= 0 else { return nil }
        let lifetime: FrameMark.Lifetime
        switch fields[2] {
        case "r": lifetime = .untilResume
        case "n": lifetime = .untilNextReply
        default: return nil
        }
        let rest = fields[3]
        guard let colon = rest.firstIndex(of: ":"), let kind = Kind(rawValue: String(rest[..<colon])) else {
            return nil
        }
        self.init(statement: String(fields[0]), frame: frame, lifetime: lifetime, kind: kind,
                  id: String(rest[rest.index(after: colon)...]))
    }

    public func mark(label: String?, adds: Bool) -> FrameMark {
        FrameMark(statementID: statement, frame: frame,
                  nodes: kind == .node ? [id] : [], edges: kind == .edge ? [id] : [],
                  readouts: kind == .readout ? [id] : [], carries: kind == .carries,
                  label: label, lifetime: lifetime, adds: adds)
    }
}

/// A cue's label rides on its `Address` part after U+001F, so the speaker, chunker and fire seam carry it unchanged.
public enum CueLabel {
    static let separator: Character = "\u{1F}"
    /// The page's limit (`web/shared/mark-label.js`).
    public static let limit = 40

    /// Whitespace collapsed and trimmed; `nil` unless 1–40 characters.
    public static func clean(_ raw: String) -> String? {
        let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty, text.count <= limit, !text.contains(separator) else { return nil }
        return text
    }

    public static func attach(_ label: String?, to address: Address) -> Address {
        guard let label, let part = address.part else { return address }
        return Address(surface: address.surface, part: part + String(separator) + label)
    }

    public static func split(_ address: Address) -> (address: Address, label: String?) {
        guard let part = address.part, let index = part.firstIndex(of: separator) else { return (address, nil) }
        let label = String(part[part.index(after: index)...])
        return (Address(surface: address.surface, part: String(part[..<index])), label.isEmpty ? nil : label)
    }
}
