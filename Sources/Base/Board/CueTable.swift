import Foundation

// The ids the voice model may cue this turn: a `⟨hl:KEY⟩` key plus the `Address` it shows.

public struct CueTable: Sendable, Equatable, Codable {
    public struct Row: Sendable, Equatable, Codable {
        /// Short, and stable for the turn.
        public let key: String
        public let address: Address
        public let label: String

        public init(key: String, address: Address, label: String) {
            self.key = key
            self.address = address
            self.label = label
        }
    }

    /// One surface per table.
    public enum Surface: Sendable, Equatable, Codable {
        case island
        case whiteboard
        /// The changes or findings of an agent report on the board, on any surface.
        case report
        /// Parts of the Loop frame a walk is paused or ended on. A cue rings the part; the view does not move.
        case frame
    }

    public let rows: [Row]
    public let surface: Surface
    /// On a whiteboard turn, a valid unknown key names an element the drawing is about to create. `nil`: unknown keys drop.
    public let reservedSurface: String?
    /// Every whiteboard element; a key naming one is a plain cue (even past the cap), never a reserved id.
    public let elementIDs: Set<String>
    public let elementSurface: String?
    /// The planned walk's surface. Cues on it are walk steps (`Cue.walk`).
    public var walkSurface: SurfaceID?

    /// At most twelve rows, island or whiteboard.
    public static let maxRows = 12

    /// The longest literal a row label quotes.
    public static let labelLimit = 40

    public init(rows: [Row], surface: Surface = .island, reservedSurface: String? = nil,
                elementIDs: Set<String> = [], elementSurface: String? = nil) {
        self.rows = rows
        self.surface = surface
        self.reservedSurface = reservedSurface
        self.elementIDs = elementIDs
        self.elementSurface = elementSurface
    }

    public var isEmpty: Bool { rows.isEmpty }

    public func address(for key: String) -> Address? {
        if let row = rows.first(where: { $0.key == key }) { return row.address }
        if let elementSurface, elementIDs.contains(key) { return Address(surface: elementSurface, part: key) }
        guard let reservedSurface, Self.isOfferableKey(key) else { return nil }
        return Address(surface: reservedSurface, part: key)
    }

    /// Appended below the cache boundary. A real-row example: a vaguer wording got no `⟨hl:…⟩` from the fast model.
    public var promptBlock: String {
        let rules: String
        switch surface {
        case .island: rules = Self.rules
        case .whiteboard: rules = Self.whiteboardRules + (reservedSurface == nil ? "" : " " + Self.reserveRule)
        case .report: rules = Self.reportRules
        case .frame: rules = Self.frameRules + " " + Self.labelRule
        }
        return ([rules] + [example].compactMap { $0 } + rows.map { "- \($0.key): \($0.label)" })
            .joined(separator: "\n")
    }

    /// The first non-root row whose label quotes a phrase, else the first non-root row.
    var example: String? {
        let pointable = rows.filter { $0.key != "root" && $0.address.part != nil }
        if let row = pointable.first(where: { Self.quotedText(of: $0.label) != nil }),
           let phrase = Self.quotedText(of: row.label) {
            return "Example: \"⟨hl:\(row.key)⟩\(phrase) is the part to look at first.\""
        }
        guard let row = pointable.first else { return nil }
        return "Example: \"⟨hl:\(row.key)⟩This part is the one to look at first.\""
    }

    /// `Callout "The title"` gives `The title`.
    public static func quotedText(of label: String) -> String? {
        guard let open = label.firstIndex(of: "\""), let close = label.lastIndex(of: "\""), open < close
        else { return nil }
        let text = label[label.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    static let rules = "Blocks on the island in view. The island lights up a block while you talk about it "
        + "only when you mark it: whenever a sentence talks about one of these blocks, write ⟨hl:id⟩ right "
        + "before the words that name it. Mark each block you talk about, at most one marker per sentence. "
        + "Only use ids from this list. The markers are not spoken."

    static let whiteboardRules = "Elements on the whiteboard. The whiteboard lights up an element while you "
        + "talk about it only when you mark it: whenever a sentence talks about one of these elements, write "
        + "⟨hl:id⟩ right before the words that name it. Mark each element you talk about, at most one marker "
        + "per sentence. Only use ids from this list. The markers are not spoken."

    static let reportRules = "Parts of the agent's report that are on the board. The view moves to one while "
        + "you talk about it only when you mark it: write ⟨hl:id⟩ right before the words that name it, at most "
        + "one marker per sentence. Only use ids from this list. The markers are not spoken."

    static let frameRules = "Parts of the frame on the island. The island rings a part while you talk about it "
        + "only when you mark it: whenever a sentence talks about one of these parts, write ⟨hl:id⟩ right before "
        + "the words that name it. Mark each part you talk about, at most one marker per sentence. Only use ids "
        + "from this list. The markers are not spoken."

    /// Label only on a marker after the first, so the first audio is never held for it.
    public static let labelRule = "You may add one short label to one marker that is not your first: write it "
        + "after a bar, ⟨hl:id|queued from A⟩. At most six words. At most one label in your answer. The label "
        + "is drawn beside the part and is not spoken."

    static let reserveRule = "To point at something that is about to be drawn, write ⟨hl:new_id⟩ with a new "
        + "short id of letters, digits and underscores that is not in the list; the drawing will use that id. "
        + "A new id names a box, not an arrow."

    public static let variantWords: Set<String> = [
        "info", "warning", "warn", "error", "success", "danger", "note", "tip", "caution", "important",
        "neutral", "primary", "secondary", "default", "muted", "accent", "positive", "negative",
    ]

    /// A marker-grammar KEY that is not a tool tag's name.
    public static func isOfferableKey(_ key: String) -> Bool {
        CueMarkers.isKey(key) && !ToolMarkupStripper.tagNames.contains(key.lowercased())
    }
}
