import Foundation
import Testing
@testable import Decide

/// TC4, resolved by construction rather than by labelling.
@Suite("A voice conversation belongs to the session you are looking at")
struct VoiceSessionBindingTests {

    @Test("selecting a different session ends the conversation")
    func selectingAnotherSessionEndsIt() {
        #expect(VoiceSessionBinding.shouldEndConversation(boundTo: "A", nowSelected: "B"))
    }

    @Test("deselecting entirely ends it too")
    func deselectingEndsIt() {
        #expect(VoiceSessionBinding.shouldEndConversation(boundTo: "A", nowSelected: nil),
                "with nothing selected there is no session in front of the person")
    }

    @Test("re-selecting the same session leaves it running")
    func sameSessionKeepsRunning() {
        #expect(VoiceSessionBinding.shouldEndConversation(boundTo: "A", nowSelected: "A") == false,
                "a refresh or a redundant selection must not kill a live conversation")
    }

    @Test("no conversation is bound, so there is nothing to end")
    func noBoundConversationIsANoOp() {
        #expect(VoiceSessionBinding.shouldEndConversation(boundTo: nil, nowSelected: "B") == false)
        #expect(VoiceSessionBinding.shouldEndConversation(boundTo: nil, nowSelected: nil) == false)
    }

    @Test("a line about another board is not spoken over the board on screen")
    func otherBoardIsSilent() {
        let a = UUID(), b = UUID()
        #expect(VoiceSessionBinding.speaksAbout(board: a, onScreen: b) == false)
        #expect(VoiceSessionBinding.speaksAbout(board: a, onScreen: nil) == false)
    }

    @Test("a line about the board on screen, or about no board, is spoken")
    func sameBoardOrNoBoardSpeaks() {
        let a = UUID()
        #expect(VoiceSessionBinding.speaksAbout(board: a, onScreen: a))
        #expect(VoiceSessionBinding.speaksAbout(board: nil, onScreen: a))
        #expect(VoiceSessionBinding.speaksAbout(board: nil, onScreen: nil))
    }
}
