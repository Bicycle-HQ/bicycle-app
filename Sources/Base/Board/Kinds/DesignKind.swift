import Foundation

extension DocumentKind {
    /// The brainstorm's design doc, written by Bicycle; its button approves then builds it. Not offered for new documents.
    public static let design = DocumentKind(
        id: "design",
        displayName: "Design",
        spokenDescription: "the design doc a brainstorm writes",
        sections: BrainstormSession.defaultDocSections,
        draft: DraftRecipe(instructions: "", reads: []),
        send: nil,
        sendLabel: nil,
        approveLabel: "Approve design"
    )
}
