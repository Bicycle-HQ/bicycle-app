import Foundation
import Testing

@testable import Base
@testable import Perceive

/// What the clipboard holds, turned into the one thing the conversation can use.
@Suite("Paste classification")
struct PasteClassifierTests {

    private static let now = Date(timeIntervalSince1970: 1_757_000_000)

    private static func classify(
        string: String? = nil, urlString: String? = nil, holdsImageOrFile: Bool = false
    ) -> PasteClassifier.Outcome {
        PasteClassifier.classify(
            PasteClassifier.Pasteboard(string: string, urlString: urlString,
                                       holdsImageOrFile: holdsImageOrFile),
            at: now)
    }

    @Test("a url item is a link")
    func urlItemIsALink() {
        let outcome = Self.classify(string: "https://example.com/a",
                                    urlString: "https://example.com/a")
        #expect(outcome == .pasted(PastedItem(kind: .link, text: "https://example.com/a",
                                              pullRequestNumber: nil, pastedAt: Self.now)))
    }

    @Test("a bare http token with no url item is still a link")
    func bareTokenIsALink() {
        let outcome = Self.classify(string: "  https://example.com/a  ")
        #expect(outcome == .pasted(PastedItem(kind: .link, text: "https://example.com/a",
                                              pullRequestNumber: nil, pastedAt: Self.now)))
    }

    @Test("a single token with no scheme is text, not a link")
    func schemelessTokenIsText() {
        let outcome = Self.classify(string: "example.com/a")
        #expect(outcome == .pasted(PastedItem(kind: .text, text: "example.com/a",
                                              pullRequestNumber: nil, pastedAt: Self.now)))
    }

    @Test("a run of text with a url inside it is text, not a link")
    func textContainingAURLIsText() {
        let body = "Have a look at this:\nhttps://example.com/a\nand tell me what you think."
        let outcome = Self.classify(string: body)
        #expect(outcome == .pasted(PastedItem(kind: .text, text: body,
                                              pullRequestNumber: nil, pastedAt: Self.now)))
    }

    @Test("a pull request link carries its number")
    func pullRequestLinkCarriesItsNumber() {
        let link = "https://github.com/marmikcfc/canvas-mac/pull/22"
        let outcome = Self.classify(string: link, urlString: link)
        #expect(outcome == .pasted(PastedItem(kind: .link, text: link,
                                              pullRequestNumber: 22, pastedAt: Self.now)))
    }

    @Test("a link that names no pull request carries no number")
    func plainLinkCarriesNoNumber() {
        guard case let .pasted(item) = Self.classify(string: "https://example.com/docs/22") else {
            Issue.record("expected a pasted link"); return
        }
        #expect(item.pullRequestNumber == nil,
                "a path segment that happens to be a number is not a pull request")
    }

    @Test("an empty clipboard is nothing at all")
    func emptyIsNothing() {
        #expect(Self.classify(string: nil) == .nothing)
        #expect(Self.classify(string: "   \n  ") == .nothing)
    }

    @Test("an image or a file is refused, with a reason the trace can print")
    func imageIsRefused() {
        #expect(Self.classify(holdsImageOrFile: true) == .refused(reason: "image"))
        #expect(Self.classify(string: "/Users/someone/a.png", holdsImageOrFile: true)
                == .refused(reason: "image"),
                "a file copied in Finder brings its path along as a string; it is still a file")
    }

    @Test("the refusal says the same sentence the hotkey refusal HUD says")
    func refusalText() {
        #expect(PasteClassifier.imageRefusal == "Clipboard is a file — images, text and links only for now.")
    }

    @Test("a pasted item counts its own words and can name its first lines")
    func wordsAndLines() {
        let item = PastedItem(kind: .text, text: "one two three\nfour five\nsix", pastedAt: Self.now)
        #expect(item.wordCount == 6)
        #expect(item.firstLines(2) == "one two three\nfour five")
        #expect(item.firstLines(9) == "one two three\nfour five\nsix")
    }
}
