import Foundation
import Testing

@testable import Base
@testable import Decide

/// VOI-52 D2 — turning an extracted `WhyBlock` into the `BriefDocument.Block`s
/// the outcome card renders.
///
/// The rule that matters is absence: `decision == nil` must produce zero
/// blocks, full stop. The first test below deliberately supplies a non-empty
/// `alternatives` alongside the nil decision — the vacuous-negative trap is a
/// test that would pass just as well if `blocks(from:)` ignored its argument
/// entirely, so this pins that the guard is actually keyed on `decision`,
/// not on the whole block being trivially empty.
@Suite("WhyBlockPresentation")
struct WhyBlockPresentationTests {

    @Test("a nil decision renders nothing, even with alternatives present")
    func nilDecisionWithAlternativesRendersNothing() {
        let whyBlock = WhyBlock(
            decision: nil,
            alternatives: [
                WhyBlock.Alternative(option: "rewrite the parser", ruledOutBy: "no time before the deadline"),
            ]
        )

        let blocks = WhyBlockPresentation.blocks(from: whyBlock)

        #expect(blocks.isEmpty, "a nil decision must render zero blocks regardless of alternatives, got \(blocks)")
    }

    @Test("the fully empty block renders nothing")
    func emptyBlockRendersNothing() {
        let blocks = WhyBlockPresentation.blocks(from: .empty)

        #expect(blocks.isEmpty)
    }

    @Test("a decision with no alternatives renders the decision line only")
    func decisionOnlyRendersOneBlock() {
        let whyBlock = WhyBlock(
            decision: "Used the sibling worktree's extractor rather than duplicating one.",
            alternatives: []
        )

        let blocks = WhyBlockPresentation.blocks(from: whyBlock)

        #expect(blocks == [
            .prose("Used the sibling worktree's extractor rather than duplicating one."),
        ])
    }

    @Test("a decision with two alternatives renders the decision then both ruled-out lines")
    func decisionWithTwoAlternativesRendersGoldenText() {
        let whyBlock = WhyBlock(
            decision: "Mapped WhyBlock into prose blocks, not a new Block case.",
            alternatives: [
                WhyBlock.Alternative(option: "add a .why Block case", ruledOutBy: "VOI-28 owns new block kinds"),
                WhyBlock.Alternative(option: "use a callout", ruledOutBy: "callout's kind is a verification register, not reasoning"),
            ]
        )

        let blocks = WhyBlockPresentation.blocks(from: whyBlock)

        #expect(blocks == [
            .prose("Mapped WhyBlock into prose blocks, not a new Block case."),
            .prose("considered add a .why Block case — ruled out by VOI-28 owns new block kinds."),
            .prose("considered use a callout — ruled out by callout's kind is a verification register, not reasoning."),
        ])
    }
}
