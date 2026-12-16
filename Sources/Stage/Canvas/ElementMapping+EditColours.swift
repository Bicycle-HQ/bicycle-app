import Foundation
import Base
import Whiteboard

// Here, not in ElementMapping.swift: the Whiteboard target cannot see `BoardEditClassifier`.
extension ElementMapping {
    /// So a colour the person changed on the page can be told from the drawn one. `nil` when not compared.
    static func renderedColours(of object: CanvasObject) -> BoardEditClassifier.Colours? {
        switch object.kind {
        case .node, .note:
            let fill = object.kind == .note ? tokenColors["note"]! : defaultBackground
            return .init(stroke: resolve(object.style.stroke, fallback: defaultStroke),
                         background: resolve(object.style.fill, fallback: fill))
        case .edge:
            return .init(stroke: resolve(object.style.stroke, fallback: defaultStroke), background: defaultBackground)
        default:
            return nil
        }
    }
}
