import Testing
@testable import Stage

@Suite("Merging typing into a rewrite")
struct BlockMergeTests {
    @Test("nothing typed: the rewrite stands")
    func untouched() {
        #expect(BlockMerge.landing(rewrite: "Short.", base: "A long sentence.", current: "A long sentence.") == "Short.")
    }
    @Test("typed during a rewrite is appended after it")
    func typedDuringRewriteIsAppended() {
        #expect(BlockMerge.landing(rewrite: "Saves are local.",
                                   base: "Boards save through the journal today.",
                                   current: "Boards save through the journal today. Keep the journal format.")
                == "Saves are local. Keep the journal format.")
    }
    @Test("words typed in the middle are appended in order")
    func middle() {
        #expect(BlockMerge.landing(rewrite: "R.", base: "one two three", current: "one new two three later")
                == "R. new later")
    }
}
