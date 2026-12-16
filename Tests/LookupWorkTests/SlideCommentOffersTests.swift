import Foundation
import Testing
@testable import Runtime
@testable import CanvasAssembly

@Suite("Slide comment offers")
@MainActor
struct SlideCommentOffersTests {
    @Test("a new comment posts one offer; Apply dispatches a brief naming each comment")
    func offersOnceAndDispatches() {
        var posts: [(String, @MainActor () -> Void)] = []; var dispatched: [[String]] = []
        let offers = SlideCommentOffers(post: { _, _, detail, apply in posts.append((detail, apply)) },
                                        dispatch: { _, _, words in dispatched.append(words) })
        let deck = URL(fileURLWithPath: "/decks/q3"), board = UUID()
        let one = [SlideComment(file: "slides/01.tsx", line: 2, text: "shrink this title")]
        offers.commentsChanged(one, deck: deck, boardID: board)
        offers.commentsChanged(one, deck: deck, boardID: board)
        #expect(posts.count == 1 && posts[0].0 == "1 comment, apply it?")
        posts[0].1()
        #expect(dispatched.count == 1)
        #expect(dispatched[0] == ["slides/01.tsx:2 — shrink this title"])
        let two = one + [SlideComment(file: "slides/02.tsx", line: 5, text: "make it blue")]
        offers.commentsChanged(two, deck: deck, boardID: board)
        #expect(posts.count == 2 && posts[1].0 == "2 comments, apply them?")
    }

    @Test("clearing comments permits a new offer when one comment returns")
    func reoffersAfterClearing() {
        var posts = 0
        let offers = SlideCommentOffers(post: { _, _, _, _ in posts += 1 }, dispatch: { _, _, _ in })
        let deck = URL(fileURLWithPath: "/decks/q3"), board = UUID()
        let comments = [SlideComment(file: "slides/01.tsx", line: 2, text: "shrink this title")]
        offers.commentsChanged(comments, deck: deck, boardID: board)
        offers.commentsChanged([], deck: deck, boardID: board)
        offers.commentsChanged(comments, deck: deck, boardID: board)
        #expect(posts == 2)
    }

    @Test("no comments, no offer")
    func silentWhenEmpty() {
        var posted = 0
        let offers = SlideCommentOffers(post: { _, _, _, _ in posted += 1 }, dispatch: { _, _, _ in })
        offers.commentsChanged([], deck: URL(fileURLWithPath: "/d"), boardID: UUID())
        #expect(posted == 0)
    }
}
