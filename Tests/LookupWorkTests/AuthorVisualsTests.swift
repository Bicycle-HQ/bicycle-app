import Foundation
import Testing
@testable import Base
@testable import Compose

/// Architecture pack: the author is told the pack's visuals in priority order.
@Suite
struct AuthorVisualsTests {

    static func lines(_ id: String) throws -> String {
        var instructions = AuthorInstructions()
        instructions.recipeSkill = try ArchitecturePackTests.pack(id)
        return instructions.planLines.joined(separator: "\n")
    }

    @Test("the visuals block lists the island sections in the contract's order")
    func visualsBlockInPriorityOrder() throws {
        let text = try Self.lines("architecture")
        let block = try #require(text.range(of: "Draw these sections in this order of priority."))
        let after = String(text[block.upperBound...])
        let order = ["#walk: Loop", "#timeline: Sequence", "#layers: Variants", "#inventory: Flow",
                     "#hotspots: TaggedItem", "#doc-drift: Callout", "#start-here: ListBlock"]
        let positions = order.compactMap { after.range(of: $0)?.lowerBound }
        #expect(positions.count == order.count)
        #expect(positions == positions.sorted())
        #expect(after.contains("#walk: Loop (required at full depth)"))
        #expect(after.contains("#inventory: Flow (required)"))
        #expect(after.contains("#hotspots: TaggedItem (optional)"))
        #expect(after.contains("light the sketch"))
    }

    /// f2aa059d (hand test 2026-11-15): with no plan field to draw from the
    /// sketch is empty, so the island says it is still being built.
    @Test("the map section points to the sketch, and says it is not drawn yet when the plan has nothing to draw")
    func mapSectionPointsToSketch() throws {
        let text = try Self.lines("architecture")
        #expect(text.contains("The section #map belongs on the sketch, and the sketch is not drawn yet"))
        #expect(text.contains("Never write that it is on the sketch."))
    }

    @Test("packs with no visuals get no visuals block")
    func noVisualsTextUnchanged() throws {
        for id in ["learn", "read", "code-change"] {
            #expect(!(try Self.lines(id)).contains("Draw these sections"), "\(id)")
        }
    }
}
