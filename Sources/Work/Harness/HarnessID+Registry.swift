import Base
import Runtime
import KnowledgeBase
import Foundation

extension HarnessID {
    /// The raw value for a harness this build does not register.
    public var displayName: String { HarnessRegistry.current.displayName(for: self) }
}
