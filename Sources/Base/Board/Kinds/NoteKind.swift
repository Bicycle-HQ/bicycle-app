import Foundation

extension DocumentKind {
    /// Also the kind for any document with no kind of its own. No Send button.
    public static let note = DocumentKind(
        id: "note",
        displayName: "Note",
        spokenDescription: "a note or any other document to write together, including a request for an editable component",
        sections: ["Notes"],
        draft: DraftRecipe(
            instructions: "Write the notes the person described, as Markdown under the heading Notes. Keep their words and terms. Use a list when they listed things. At most 200 words.",
            reads: [.conversation, .anchored]
        ),
        send: nil,
        sendLabel: nil
    )
}
