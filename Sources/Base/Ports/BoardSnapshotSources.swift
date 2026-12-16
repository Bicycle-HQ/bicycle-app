import Foundation

/// What the board snapshot (`AppBoardStateProvider`) reads from modules beside Stage. Implemented in CanvasAssembly.
public protocol BoardSnapshotSources: Sendable {
    /// Newest first.
    func reports(board: UUID) -> [Decide.Report]
    /// `resolve` turns an address into the board's one, where the view moves, and its name.
    func reportEntries(_ reports: [Decide.Report],
                       resolve: (Address) -> (address: Address, shown: Address?, name: String))
        -> [Decide.ReportEntry]
    /// From an island's OpenUI document.
    func followUpQuestions(in document: String) -> [String]
}
