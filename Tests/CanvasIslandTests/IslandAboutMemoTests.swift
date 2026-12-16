import Foundation
import Testing
@testable import Base
@testable import Stage

struct IslandAboutMemoTests {
    private func pasted(_ text: String) -> CanvasObject {
        CanvasObject(id: "i", kind: .island, frame: BoardRect(x: 0, y: 0, width: 10, height: 10), author: .model,
                     island: .init(minimized: false, pastedText: text))
    }

    @Test("the about line follows the island's content and is kept while it does not change")
    func memoFollowsContent() {
        let memo = IslandAbout.Memo()
        #expect(memo.line(for: pasted("Alice sends the order."), kind: "Note", brief: nil, pageTitle: nil)
                == "Alice sends the order.")
        #expect(memo.line(for: pasted("Bob ships it."), kind: "Note", brief: nil, pageTitle: nil) == "Bob ships it.")
    }

    @Test("an OpenUI source gives its first three worded strings")
    func openUIStopsAtThree() {
        let source = #"x = Card("a", "one two", "b", "three four", "five six", "seven eight")"#
        #expect(IslandAbout.openUICandidates(source) == ["one two", "three four", "five six"])
    }
}
