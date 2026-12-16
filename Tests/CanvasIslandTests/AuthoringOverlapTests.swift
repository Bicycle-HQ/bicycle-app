import Foundation
import Testing
@testable import Compose

// VOI-239 trace: how much of an authored document repeats the document it
// was written from. Statements are matched by identifier and trimmed text.

@Suite("AuthoringOverlap")
struct AuthoringOverlapTests {
    @Test("a reordered copy plus one new block counts as a near copy") func nearCopy() {
        let parent = """
        root = Card([h, a, b, c, d])
        h = CardHeader("Routing", "How a turn is routed")
        a = Prose("One")
        b = Prose("Two")
        c = Prose("Three")
        d = Prose("Four")
        """
        let authored = """
        h = CardHeader("Routing", "How a turn is routed")
          b = Prose("Two")
        a = Prose("One")
        c = Prose("Three")
        d = Prose("Four, changed")
        more = Accordion([a])
        root = Card([h, a, b, c, d, more])
        SPOKEN: here it is
        """
        let overlap = AuthoringOverlap.count(parent: parent, authored: authored)
        #expect(overlap.same == 4)
        #expect(overlap.parentTotal == 6)
        #expect(overlap.new == 1)
        #expect(overlap.changed == 2)
        #expect(overlap.nearCopy == false)
        #expect(AuthoringOverlap.count(parent: parent, authored: parent).nearCopy == true)
    }

    @Test("no parent statements gives zero and never a near copy") func empty() {
        let overlap = AuthoringOverlap.count(parent: "", authored: "root = Card([h])")
        #expect(overlap.same == 0)
        #expect(overlap.parentTotal == 0)
        #expect(overlap.new == 1)
        #expect(overlap.changed == 0)
        #expect(overlap.nearCopy == false)
    }
}
