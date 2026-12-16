import Foundation

extension DocumentKind {
    /// Send dispatches it. Its body is the agent brief (`TaskBrief`); no model drafts it.
    public static let brief = DocumentKind(
        id: "brief",
        displayName: "Brief",
        spokenDescription: "a brief for a background agent, written and checked before it is sent",
        sections: TaskBrief.headings,
        draft: DraftRecipe(instructions: "", reads: [.conversation]),
        send: .dispatchToAgent,
        sendLabel: "Send to agent"
    )
}
