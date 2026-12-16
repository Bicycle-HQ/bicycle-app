import Foundation
import Observation
import SwiftUI

/// Unsent text, one draft per board, so nothing typed on one board shows on another.
@MainActor
@Observable
final class BoardDrafts {
    struct Draft: Equatable {
        var text = ""
    }

    private var drafts: [UUID: Draft] = [:]

    subscript(boardID: UUID) -> Draft {
        get { drafts[boardID] ?? Draft() }
        set { drafts[boardID] = newValue == Draft() ? nil : newValue }
    }

    func text(_ boardID: UUID) -> Binding<String> {
        Binding(get: { self[boardID].text }, set: { self[boardID].text = $0 })
    }
}
