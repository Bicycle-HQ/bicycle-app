#if DEBUG
// Demo boards carry paths on the owner's Mac: debug builds only.
import Foundation

/// A demo whose file returns nil is skipped with a message.
extension DemoSeed {
    static let registryOrder = ["investment", "inference", "pr28", "ambient"]

    static var registry: [String: DemoBoardSpec] {
        var all: [String: DemoBoardSpec] = [:]
        for spec in [investment, inference, pr28, ambient].compactMap({ $0 }) { all[spec.key] = spec }
        return all
    }
}
#endif
