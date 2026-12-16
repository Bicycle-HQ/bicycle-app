import Foundation
import Testing
@testable import Base
@testable import Compose

@Suite("Block edit composer")
struct BlockEditComposerTests {
    @Test("dictate sends the dictate prompt with terms, conversation and the block")
    func dictateMessage() async {
        let seen = Recorder()
        let composer = BlockEditComposer(call: { instructions, message in
            await seen.set(instructions, message); return "  The newest edit wins.  " })
        let input = BlockEditInput(mode: .dictate, blockMarkdown: "Boards save.", section: "Context",
                                   words: "the newest edit wins", documentMarkdown: "## Context\n\nBoards save.",
                                   terms: ["Bicycle", "8 GB"], conversation: [ConversationMessage(role: .user, text: "it has to work on my mac")])
        #expect(await composer.compose(input) == "The newest edit wins.")
        let (instructions, message) = await seen.value
        #expect(instructions == BlockEditComposer.dictatePrompt)
        #expect(message.contains("Terms: Bicycle, 8 GB"))
        #expect(message.contains("Section: Context"))
        #expect(message.contains("Words: the newest edit wins"))
    }

    @Test("instruct sends the block and the highlighted passage")
    func instructMessage() {
        let message = BlockEditComposer.message(for: BlockEditInput(mode: .instruct(selected: "8 GB Mac"),
            blockMarkdown: "Must work on an 8 GB Mac.", section: "Context", words: "make that sixteen", documentMarkdown: ""))
        #expect(message.contains("Block:\nMust work on an 8 GB Mac."))
        #expect(message.contains("Highlighted: 8 GB Mac"))
        #expect(message.contains("Instruction: make that sixteen"))
    }

    @Test("a timeout or empty reply is nil")
    func fails() async {
        let slow = BlockEditComposer(timeout: 0.05, call: { _, _ in try await Task.sleep(for: .seconds(2)); return "late" })
        #expect(await slow.compose(BlockEditInput(mode: .dictate, blockMarkdown: "", section: nil, words: "x", documentMarkdown: "")) == nil)
        let empty = BlockEditComposer(call: { _, _ in "   " })
        #expect(await empty.compose(BlockEditInput(mode: .dictate, blockMarkdown: "", section: nil, words: "x", documentMarkdown: "")) == nil)
    }
}
private actor Recorder { var value = ("", ""); func set(_ a: String, _ b: String) { value = (a, b) } }
