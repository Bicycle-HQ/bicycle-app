import Foundation
import Testing
@testable import KnowledgeBase
@testable import Compose

/// The developer trace lines that say whether a voice turn carried a working memory, and when a repository's
/// seed was stored.
struct WorkingMemoryTraceTests {

    @Test("the per-turn context line says memory off when the setting is off")
    func off() {
        #expect(WorkingMemoryTrace.contextSuffix(enabled: false, memoryVersion: nil, memoryCharacters: 0) == " memory off")
        #expect(WorkingMemoryTrace.contextSuffix(enabled: false, memoryVersion: 3, memoryCharacters: 10) == " memory off")
    }

    @Test("the per-turn context line says memory none when on with no memory and no seed")
    func none() {
        #expect(WorkingMemoryTrace.contextSuffix(enabled: true, memoryVersion: nil, memoryCharacters: 0) == " memory none")
    }

    @Test("the per-turn context line names the version and size when a memory or seed was used")
    func used() {
        #expect(WorkingMemoryTrace.contextSuffix(enabled: true, memoryVersion: 4, memoryCharacters: 1234)
                == " memory v=4 1234 chars")
        #expect(WorkingMemoryTrace.contextSuffix(enabled: true, memoryVersion: 0, memoryCharacters: 80)
                == " memory v=0 80 chars")
    }

    @Test("the conversation-build line says v=<n>, seed, or none")
    func conversationLine() {
        let board = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        #expect(WorkingMemoryTrace.conversationLine(boardID: board, memoryVersion: 2)
                == "working memory for board=00000000-0000-0000-0000-00000000000B: v=2")
        #expect(WorkingMemoryTrace.conversationLine(boardID: board, memoryVersion: 0)
                == "working memory for board=00000000-0000-0000-0000-00000000000B: seed")
        #expect(WorkingMemoryTrace.conversationLine(boardID: board, memoryVersion: nil)
                == "working memory for board=00000000-0000-0000-0000-00000000000B: none")
    }

    @Test("the trace names the conversation summary as its own section (VOI-175)")
    func traceHasASummarySection() {
        let assembled = VoiceContext.Assembled(
            prompt: "PREAMBLE\nMEMORY\nSUMMARY\nVOLATILE",
            cacheablePrefixLength: "PREAMBLE\nMEMORY\nSUMMARY\n".count,
            hasFacts: true, memoryVersion: 4, memoryText: "MEMORY\n", summaryText: "SUMMARY\n")
        let rendered = VoiceContextTrace.render(assembled: assembled, previousPrefixHash: nil).text
        #expect(rendered.contains("--- preamble and repository state ---\nPREAMBLE\n"))
        #expect(rendered.contains("--- working memory v=4 ---\nMEMORY\n"))
        #expect(rendered.contains("--- conversation summary ---\nSUMMARY\n"))
        #expect(rendered.contains("--- volatile ---\nVOLATILE"))
        // The sections appear in the order the prompt does.
        let order = ["--- preamble and repository state ---", "--- working memory v=4 ---",
                     "--- conversation summary ---", "--- volatile ---"]
            .map { rendered.range(of: $0)!.lowerBound }
        #expect(order == order.sorted())
    }

}
