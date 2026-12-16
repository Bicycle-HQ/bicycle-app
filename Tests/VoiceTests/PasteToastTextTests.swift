import Foundation
import Testing

@testable import Base
@testable import Perceive

/// What the paste toast says.
@Suite("Paste toast text")
struct PasteToastTextTests {

    @Test("a link shows its host and path, without the scheme")
    func linkPreview() {
        let text = PasteToastText.make(
            PastedItem(kind: .link, text: "https://github.com/marmikcfc/canvas-mac/pull/22",
                       pullRequestNumber: 22),
            talkIsOn: true)

        #expect(text.symbolName == "link")
        #expect(text.title == "Pasted")
        #expect(text.kindWord == "link")
        #expect(text.preview == "github.com/marmikcfc/canvas-mac/pull/22")
        #expect(text.pullRequestPill == "PR 22")
        #expect(text.talkHint == nil)
        #expect(!text.isMuted)
    }

    @Test("a link that names no pull request shows no second pill")
    func linkWithoutAPullRequest() {
        let text = PasteToastText.make(
            PastedItem(kind: .link, text: "https://example.com/docs/getting-started"), talkIsOn: true)
        #expect(text.pullRequestPill == nil)
        #expect(text.preview == "example.com/docs/getting-started")
    }

    @Test("text shows its word count and its first line")
    func textPreview() {
        let body = "Retrieval before ranking.\nThen the second model."
        let text = PasteToastText.make(PastedItem(kind: .text, text: body), talkIsOn: true)

        #expect(text.symbolName == "doc.plaintext")
        #expect(text.kindWord == "text")
        #expect(text.preview == "7 words · \"Retrieval before ranking.…\"",
                "the ellipsis says there is more than the one line showing")
        #expect(text.pullRequestPill == nil)
    }

    @Test("a single short line shows with no ellipsis, and a thousand words shows grouped")
    func oneLineAndGrouping() {
        let single = PasteToastText.make(PastedItem(kind: .text, text: "just the one line"),
                                         talkIsOn: true)
        #expect(single.preview == "4 words · \"just the one line\"")

        let long = PasteToastText.make(
            PastedItem(kind: .text, text: String(repeating: "word ", count: 1_240)), talkIsOn: true)
        #expect(long.preview.hasPrefix("1,240 words · "))
    }

    @Test("a very long first line is clipped")
    func longFirstLineIsClipped() {
        let line = String(repeating: "a", count: 200)
        let text = PasteToastText.make(PastedItem(kind: .text, text: line), talkIsOn: true)
        #expect(text.preview == "1 words · \"\(String(repeating: "a", count: PasteToastText.previewLineLimit))…\"")
    }

    @Test("with Talk off the toast says the paste is waiting, and recedes")
    func talkOff() {
        let text = PasteToastText.make(
            PastedItem(kind: .link, text: "https://example.com/a"), talkIsOn: false)
        #expect(text.talkHint == "· press Talk to use it")
        #expect(text.isMuted, "an accent that is not doing anything yet is not an accent")
    }
}
