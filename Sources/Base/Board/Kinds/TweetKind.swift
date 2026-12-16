import Foundation

extension DocumentKind {
    /// No Send button.
    public static let tweet = DocumentKind(
        id: "tweet",
        displayName: "Tweet",
        spokenDescription: "a tweet or short social media post to write together",
        sections: ["Draft"],
        draft: DraftRecipe(
            instructions: "Write one tweet from what the person said in the conversation, as Markdown under the heading Draft. Keep their words and point of view; do not invent facts. No hashtags unless they asked for them. At most 280 characters.",
            reads: [.conversation, .anchored]
        ),
        send: nil,
        sendLabel: nil,
        otherNames: ["x post"]
    )
}
