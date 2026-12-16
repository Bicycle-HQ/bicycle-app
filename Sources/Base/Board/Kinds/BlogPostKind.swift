import Foundation

extension DocumentKind {
    /// Title, outline, then the draft. No Send button.
    public static let blogPost = DocumentKind(
        id: "blog_post",
        displayName: "Blog post",
        spokenDescription: "a blog post or article to write together, with a title, an outline and a draft",
        sections: ["Title", "Outline", "Draft"],
        draft: DraftRecipe(
            instructions: "Write a blog post from what the person said in the conversation, as Markdown under three headings: Title (one line), Outline (a list of the main points in order) and Draft (the post in short paragraphs that follow the outline). Keep their words, terms and point of view; do not invent facts, numbers or quotes. At most 400 words.",
            reads: [.conversation, .anchored, .topic]
        ),
        send: nil,
        sendLabel: nil,
        otherNames: ["blog", "post", "article"]
    )
}
