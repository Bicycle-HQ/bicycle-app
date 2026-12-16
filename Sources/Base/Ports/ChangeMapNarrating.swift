import Foundation

// One model call writes the change map walk: the gist, then a note per changed card. `ChangeMapNarrator` (Compose) implements it.

public struct ChangeMapNotes: Sendable, Equatable {
    /// Two sentences about the whole PR, said with the whole map in view.
    public var gist: String
    /// By card id. An unchanged card has none.
    public var notes: [String: String]

    public init(gist: String, notes: [String: String]) {
        self.gist = gist
        self.notes = notes
    }
}

public protocol ChangeMapNarrating: Sendable {
    /// Nil when the model failed or wrote nothing usable.
    func notes(for map: ChangeMap) async -> ChangeMapNotes?
}
