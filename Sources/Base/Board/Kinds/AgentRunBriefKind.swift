import Foundation

extension DocumentKind {
    /// An asking agent run's brief: no model, no button (the card sends it). Not offered for new documents.
    public static let agentRunBrief = DocumentKind(
        id: "agent-run-brief",
        displayName: "Agent run brief",
        spokenDescription: "the brief doc an agent run writes beside its card",
        sections: TaskBrief.headings,
        draft: DraftRecipe(instructions: "", reads: []),
        send: nil,
        sendLabel: nil
    )
}
