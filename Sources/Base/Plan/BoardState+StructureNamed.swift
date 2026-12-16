import Foundation

// Read by Decide (focus on a structure) and the staging adapter.
extension Decide.BoardState.Structure {
    /// Only when the words name exactly one: "the overview diagram" is a diagram.
    public static func named(in words: String) -> Self? {
        let tokens = Set(words.lowercased().split { !$0.isLetter }.map(String.init))
        var named: [Self] = []
        if !tokens.isDisjoint(with: ["diagram", "diagrams", "flowchart", "flow", "chart", "sequence"]) {
            named.append(.diagram)
        }
        if !tokens.isDisjoint(with: ["table", "tables"]) { named.append(.table) }
        if !tokens.isDisjoint(with: ["list", "lists", "timeline", "checklist"]) { named.append(.list) }
        return named.count == 1 ? named[0] : nil
    }
}
