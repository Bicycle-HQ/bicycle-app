import Foundation

/// The walk player marks a step's pseudocode line on the board's code support island as the step plays.
@MainActor
public enum ExplainCodeIslands {
    public static var latest: [UUID: String] = [:]
}
