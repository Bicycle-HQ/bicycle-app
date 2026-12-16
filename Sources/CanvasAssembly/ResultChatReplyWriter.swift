import Base
import Runtime
import Compose
import Foundation

/// Turns a finished run's raw report into a short Markdown chat reply, in one call on the authoring route.
package struct ResultChatReplyWriter: Sendable {
    static let system = """
        A background agent finished a task for the person. Write Bicycle's chat reply about it.
        Start with what the person asked and what was found. Then say what to do next, if anything.
        Use short, plain sentences, one idea each. Keep it under about 150 words.
        Use Markdown only where it helps: a short heading, a bullet list, or a small table for items that compare.
        Put file names, commands and code names in `backticks`. Keep links as Markdown links.
        Use only facts from the agent's report. Do not mention the brief, the agent's instructions or these rules.
        Reply with the Markdown only.
        """
    static let reportCap = 12_000

    private let model: any CollaborationModel
    private let timeout: Duration

    package init(model: any CollaborationModel, timeout: Duration = .seconds(20)) {
        self.model = model
        self.timeout = timeout
    }

    /// Nil when the call fails, comes back empty or runs past `timeout`; the chat then shows the agent's own report.
    package func write(request: String, report: String) async -> String? {
        let user = "What the person asked:\n\(request)\n\nThe agent's report:\n\(report.prefix(Self.reportCap))"
        let (model, timeout) = (model, timeout)
        let reply = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                try? await ModelTrace.$purpose.withValue(BicycleCloudModels.Purpose.author) {
                    try await model.answer(system: Self.system, messages: [ConversationMessage(role: .user, text: user)])
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let trimmed = reply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
