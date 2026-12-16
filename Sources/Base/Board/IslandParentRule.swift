import Foundation

/// Why a new island got its parent, named for the trace; "no parent" is an answer with a reason too.
public enum IslandParentRule: String, Sendable {
    /// The turn came from a click on an island.
    case click
    /// The run's turn amends this island (its turn record).
    case turn
    /// A later run of a task: parent is the task's island.
    case task
    /// A workflow step: parent is the island of a step whose output it was given.
    case workflow
    /// No parent, and no edge.
    case none
}
