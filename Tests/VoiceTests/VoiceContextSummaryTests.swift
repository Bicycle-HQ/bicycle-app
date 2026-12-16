import Foundation
import Testing
@testable import KnowledgeBase

@Suite("VoiceContext — the conversation summary")
struct VoiceContextSummaryTests {
    private func context() throws -> VoiceContext {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vc-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return VoiceContext(store: FactStore(directory: dir))
    }

    @Test("a summary lands ABOVE the cache boundary — stable across turns")
    func summaryIsInStablePrefix() throws {
        let ctx = try context()
        let a = try ctx.assemble(sessionID: "s", conversationSummary: "we agreed on X")
        let stable = String(a.prompt.prefix(a.cacheablePrefixLength))
        #expect(stable.contains("we agreed on X"))
    }

    @Test("no summary: prompt is byte-identical to before this feature existed")
    func noSummaryIsUnchanged() throws {
        let ctx = try context()
        let without = try ctx.assemble(sessionID: "s")
        let nilled = try ctx.assemble(sessionID: "s", conversationSummary: nil)
        let empty = try ctx.assemble(sessionID: "s", conversationSummary: "")
        #expect(without == nilled && nilled == empty)
        #expect(!without.prompt.contains("last conversation on this board"))
    }

    @Test("the summary is introduced as prior understanding, not as instructions")
    func summaryPreface() throws {
        let a = try context().assemble(sessionID: "s", conversationSummary: "X")
        #expect(a.prompt.contains("do not re-ask what it already settles"))
    }
}
