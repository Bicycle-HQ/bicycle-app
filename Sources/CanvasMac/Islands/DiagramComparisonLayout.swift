import Foundation

/// How an island shows the before and after states of one diagram.
enum DiagramComparisonLayout: String, CaseIterable {
    case split
    case unified

    static let storageKey = "diagramComparisonLayout"

    static var current: DiagramComparisonLayout {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .split
    }
}
