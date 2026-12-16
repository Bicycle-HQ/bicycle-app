import Foundation

/// A page's `.action`, forwarded to `BoardCanvasCoordinator.onIslandAction`. `paramsJSON` is verbatim.
public struct IslandAction: Equatable, Sendable {
    public let actionType: String
    public let paramsJSON: String
    public let message: String

    public init(actionType: String, paramsJSON: String, message: String) {
        self.actionType = actionType
        self.paramsJSON = paramsJSON
        self.message = message
    }
}
