import Foundation


public enum BicycleSocketMessage: Sendable, Equatable {
    case text(String)
    case binary(Data)
}

