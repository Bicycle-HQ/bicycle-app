import Foundation
import Testing

@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Perceive
@testable import Decide
@testable import Compose

/// A pasted or dropped image reaches the conversation as the path of the file Canvas saved: the voice model
/// is told it exists, the agent's brief carries the composer's "Attached image" block.
@Suite("Pasted image")
struct PastedImageTests {

    private static let path = "/tmp/Canvas/images/board/image-1.png"

    @Test("the voice preface names the saved path and says the model cannot see it")
    func prefaceNamesPath() {
        let preface = VoiceContext.pastedPreface(PasteClassifier.image(savedAt: Self.path))
        #expect(preface.contains("The user pasted an image, saved at \(Self.path)."))
        #expect(preface.contains(PastedItem.imageVisibilityGuard))
    }

    /// On the board-record path the voice read only "Image file at <path>" and described a picture it never saw.
    @Test("the board record's image fact carries the same guard, and the voice section keeps it whole")
    func boardRecordFactCarriesGuard() {
        let fact = BoardContextBuilder.fact(paste: PasteClassifier.image(savedAt: Self.path))
        #expect(fact.text.contains(Self.path))
        #expect(fact.text.contains(PastedItem.imageVisibilityGuard))

        let record = BoardContext(builtAt: Date(), facts: BoardContext.Facts(pastes: [fact]))
        #expect(BoardContextViews.voicePromptSection(record).contains(PastedItem.imageVisibilityGuard))
    }

    @Test("the toast shows a photo symbol and the file name")
    func toastShowsFileName() {
        let toast = PasteToastText.make(PasteClassifier.image(savedAt: Self.path), talkIsOn: true)
        #expect(toast.symbolName == "photo")
        #expect(toast.kindWord == "image")
        #expect(toast.preview == "image-1.png")
    }
}
