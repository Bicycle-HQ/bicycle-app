import Foundation
import Testing
@testable import KnowledgeBase
@testable import Work

/// The memory manager's instruction (VOI-148) is generic to any project with
/// files, and quotes the output limit the request enforces.
struct MemoryManagerPromptTests {

    private static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
    }

    @Test("the instruction and the format name no software-only word")
    func noSoftwareWords() {
        for text in [MemoryManagerPrompt.instruction, MemoryManagerPrompt.outputFormat] {
            let words = Self.words(text)
            for banned in ["repository", "repositories", "repo", "commit", "commits", "git", "software",
                           "function", "functions", "compile", "build"] {
                #expect(!words.contains(banned), "found \"\(banned)\"")
            }
        }
    }

    /// The plan's exact wording names code once, as one example in a list of
    /// kinds of file. That is the only place it may appear.
    @Test("code is named only as one example among kinds of file")
    func codeOnlyAsAnExample() {
        let words = Self.words(MemoryManagerPrompt.system)
        // 3f9bb8aa (VOI-202): the detailed L1 wording names code a second
        // time, again only as one example of what a folder holds.
        #expect(words.filter { $0 == "code" }.count == 2)
        #expect(MemoryManagerPrompt.instruction.contains("(code, research material, or anything else)"))
        #expect(MemoryManagerPrompt.instruction.contains("files: code, documents, research notes, designs, data."))
    }

    @Test("the instruction states the 50,000-token limit the request sends")
    func statesTheLimit() {
        #expect(MemoryManagerPrompt.instruction.contains("50,000"))
        #expect(WorkingMemory.maxTokens == 50_000)
    }

    @Test("the system prompt is the instruction, then the output format")
    func systemOrder() {
        let system = MemoryManagerPrompt.system
        #expect(system.hasPrefix(MemoryManagerPrompt.instruction))
        #expect(system.hasSuffix(MemoryManagerPrompt.outputFormat))
        #expect(MemoryManagerPrompt.outputFormat.contains("<disk>"))
        #expect(MemoryManagerPrompt.outputFormat.contains("<reasons>"))
    }

    @Test("the instruction separates disk from cache and says the manager is not the only writer (VOI-175)")
    func addressedWriting() {
        let instruction = MemoryManagerPrompt.instruction
        #expect(instruction.contains("It changes when the project changed"))
        #expect(instruction.contains("Cache is task-level"))
        #expect(instruction.contains("You are not the only writer."))
        #expect(instruction.contains("Write out only the entries you are adding or changing."))
        #expect(instruction.contains("what deeper understanding it discovered"))
        #expect(instruction.contains("natural follow-ups"))

        let format = MemoryManagerPrompt.outputFormat
        #expect(format.contains("<remove id=\"short-stable-id\"/>"))
        #expect(format.contains("Leave this tag out when the big picture has not changed."))
    }
}
