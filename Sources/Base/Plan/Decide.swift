import Foundation

/// The one decider. `plan` is pure: same input, board and thresholds give the same `TurnPlan`.
/// Rules: DecideRules.swift; pause-vs-final revision: `revise` in Revision.swift.
public enum Decide {}
