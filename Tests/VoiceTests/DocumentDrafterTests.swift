import Foundation
import Testing
@testable import Base
@testable import Compose

@Suite("Document drafter")
struct DocumentDrafterTests {
    @Test("brief output in Task/Context/Done when lines becomes blocks in section order, with the question split off")
    func briefBlocks() {
        let draft = DocumentDrafter.parse("Task: Let a board work offline.\nDone when: Same content after reconnect.\nContext: One person per board.\nQuestion: Which edit wins?",
                                          sections: ["Task", "Context", "Done when"])
        #expect(draft.blocks.map(\.markdown) == ["## Task", "Let a board work offline.", "## Context", "One person per board.",
                                                 "## Done when", "Same content after reconnect."])
        #expect(draft.question == "Which edit wins?")
    }

    @Test("## headings are read case-insensitively, and text before any section goes to the first")
    func headingsAndLeadingText() {
        let draft = DocumentDrafter.parse("Offline first.\n## context\nOne person.", sections: ["Task", "Context"])
        #expect(draft.blocks.map(\.markdown) == ["## Task", "Offline first.", "## Context", "One person."])
        #expect(draft.question == nil)
    }

    @Test("a draft's bodies take the seeded body block ids")
    func amendmentsKeepSeededIDs() throws {
        let seeded = EditableDocument.seeded(kind: .brief, title: "T")
        let draft = DocumentDrafter.parse("Task: Do it.\nContext: - a\n\n- b", sections: DocumentKind.brief.sections)
        let amendments = DocumentDrafter.amendments(for: draft, onto: seeded)
        #expect(amendments.map(\.0.part) == [seeded.blocks[1].id, seeded.blocks[3].id])
        try #require(amendments.count == 2)
        #expect(amendments[0].1.first?.id == seeded.blocks[1].id)
        #expect(amendments[1].1.first?.id == seeded.blocks[3].id)
        #expect(amendments[1].1.map(\.markdown) == ["- a", "- b"])
    }

    @Test("a kind's draft uses its own instructions plus the question rule, and reads only what it declares")
    func usesKind() async {
        let seen = Recorder()
        let drafter = DocumentDrafter(call: { i, m in await seen.set(i, m); return "Notes: - one\n- two" })
        let input = DocumentDraftInput(utterance: "start a note", conversation: [ConversationMessage(role: .user, text: "I want this, I want that")],
                                       workingMemory: "secret memory", filesInPlay: [])
        let draft = await drafter.draft(kind: .note, input: input)
        let (instructions, message) = await seen.value
        #expect(instructions == DocumentKind.note.draft.instructions + "\n\n" + DocumentDrafter.questionRule)
        #expect(message.contains("I want this, I want that"))
        #expect(!message.contains("secret memory"))
        #expect(draft?.blocks.map(\.markdown) == ["## Notes", "- one\n- two"])
    }

    @Test("a failed or timed-out call gives no draft")
    func failureIsNil() async {
        struct Down: Error {}
        let failed = DocumentDrafter(call: { _, _ in throw Down() })
        #expect(await failed.draft(kind: .note, input: DocumentDraftInput(utterance: "start a note")) == nil)
        let slow = DocumentDrafter(timeout: 0.05, call: { _, _ in
            try await Task.sleep(nanoseconds: 2_000_000_000); return "Notes: late" })
        #expect(await slow.draft(kind: .note, input: DocumentDraftInput(utterance: "start a note")) == nil)
    }
}

private actor Recorder { var value = ("", ""); func set(_ a: String, _ b: String) { value = (a, b) } }
