import Foundation
import Base

extension Decide.BoardState {
    public func place(at address: Address) -> Place? {
        places.first { $0.address == address } ?? parts.first { $0.address == address }
    }
}
