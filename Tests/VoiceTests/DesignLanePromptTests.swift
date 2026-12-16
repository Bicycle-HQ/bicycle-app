import Foundation
import Testing
@testable import Base

/// Rule 2: a question about how to build or change something is answered with a DRAWN plan, not with a spoken list.
@Suite("Design lane prompt (VOI-176)")
struct DesignLanePromptTests {

    /// The vocabulary is priced per turn (`VoiceReplyTests`).
    @Test("the plan rule fits inside the vocabulary budget")
    func stillUnderBudget() throws {
        let data = try JSONSerialization.data(withJSONObject: VoiceTool.all.map(\.anthropicJSON))
        // Raised 1,700 -> 1,950 when `reroute_background_task` joined the vocabulary: the ceiling exists to
        // make growth deliberate, not to forbid it, and the sixth tool measures 1,928.
        #expect(data.count / 4 <= 1_950)
    }
}
