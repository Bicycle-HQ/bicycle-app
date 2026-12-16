import Foundation
import Base

/// Maps an extracted `WhyBlock` to the outcome card's blocks. A `nil` decision renders nothing: the
/// presenter must not fabricate what the extractor refused to.
public enum WhyBlockPresentation {
    /// The decision verbatim, then one "considered <option> — ruled out by <reason>." per alternative. `[]` when `decision` is `nil`.
    public static func blocks(from whyBlock: WhyBlock) -> [BriefDocument.Block] {
        guard let decision = whyBlock.decision else { return [] }

        var blocks: [BriefDocument.Block] = [.prose(decision)]
        for alternative in whyBlock.alternatives {
            blocks.append(.prose("considered \(alternative.option) — ruled out by \(alternative.ruledOutBy)."))
        }
        return blocks
    }
}
