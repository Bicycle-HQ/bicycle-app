import Foundation

/// A node selected on the sketch: its label and the id the model uses.
public struct SketchSelection: Sendable, Equatable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}
