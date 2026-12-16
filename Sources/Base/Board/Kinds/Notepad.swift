import Foundation

// The board's notepad: one `note` document holding what the person and Canvas agreed; the dispatch brief reads it first.

public enum Notepad {

    /// A board has at most one.
    public static let title = "Notepad"

    public static let spokenName = "notepad"

    /// Words.
    public static let draftWordLimit = 400

    /// Words. Past this Canvas stops adding on its own; the person's and explicit edits still land.
    public static let wordCap = 3_000

    /// Characters, about the word cap.
    public static let briefCharacterLimit = 20_000

    public static func isNotepad(kindID: DocumentKind.ID, title: String) -> Bool {
        kindID == DocumentKind.note.id
            && title.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(Self.title) == .orderedSame
    }

    /// Starts the notepad, or focuses it when it exists.
    public static func asksToStart(_ text: String) -> Bool {
        let words = spaced(text)
        guard !isQuestion(words), !asksToSend(text) else { return false }
        if startPhrases.contains(where: words.contains) { return true }
        return words.contains(" notepad ")
            && [" start ", " open ", " make ", " create ", " keep ", " use ", " new "].contains(where: words.contains)
    }

    /// Starts the notepad only when the board has none; otherwise the turn is an ordinary edit.
    public static func asksToNoteDown(_ text: String) -> Bool {
        let words = spaced(text)
        guard !isQuestion(words) else { return false }
        return noteDownPhrases.contains(where: words.contains)
    }

    static let startPhrases = [
        " keep a note ", " keep note of ", " keep notes ", " keep a notepad ", " take notes ", " take a note of ",
        " keep track of everything ", " keep track of this ", " keep track of that ", " keep track of it ",
        " keep track of what ", " keep track of all ", " keep track of our ", " keep track of the decisions ",
        " start a notepad ", " start the notepad ", " open a notepad ", " open the notepad ",
    ]

    static let noteDownPhrases = [
        " note that down ", " note this down ", " note it down ", " note down ", " jot that down ", " jot this down ",
        " write that down ", " write this down ", " make a note of ",
    ]

    /// A question about notes does not start one; a polite request does.
    static func isQuestion(_ words: String) -> Bool {
        [" what ", " why ", " how ", " when ", " where ", " who ", " is ", " are ", " do ", " does ", " did "]
            .contains(where: words.hasPrefix)
    }

    static func spaced(_ text: String) -> String {
        " " + text.lowercased().map { $0.isLetter || $0 == "'" ? $0 : " " }.map(String.init).joined()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ") + " "
    }

    // MARK: - Writing mode

    /// Spoken as a turn by the "Send to agent" button (clicks are turns).
    public static let sendTurnWords = "Send the notepad to an agent."

    public static let sendAction = "sendNotepad"
    public static let sendLabel = "Send to agent"

    /// "the notepad", "use the notes", "what we noted".
    public static func refersTo(_ text: String) -> Bool {
        let words = spaced(text)
        return [" notepad ", " notepad's ", " the notes ", " our notes ", " my notes ", " what we noted ",
                " what we've noted ", " what i noted ", " what we wrote down ", " what i wrote down "]
            .contains(where: words.contains)
    }

    /// The notepad as a result's destination (`TaskRef.usesNotepad`); never starts the notepad alone when an agent is asked for.
    public static func namesAsDestination(_ text: String) -> Bool {
        let words = spaced(text)
        return [" on a notepad ", " on the notepad ", " on my notepad ", " in a notepad ", " in the notepad ",
                " in my notepad ", " to the notepad ", " into the notepad ", " into a notepad "]
            .contains(where: words.contains)
    }

    /// The verb must be said with the notepad, so "open a notepad and build a list" is not one.
    public static func asksToSend(_ text: String) -> Bool {
        let words = spaced(text)
        guard !isQuestion(words) else { return false }
        return sendPhrases.contains(where: words.contains)
    }

    static let sendPhrases = [
        " send the notepad ", " send notepad ", " send my notepad ", " send our notepad ", " send this notepad ",
        " send the notes ", " send our notes ", " send what's in the notepad ", " send what is in the notepad ",
        " send everything in the notepad ", " send what we noted ", " dispatch the notepad ",
        " give the notepad to ", " hand the notepad to ", " build the notepad ", " build from the notepad ",
        " build what's in the notepad ", " build what is in the notepad ", " build what we noted ",
        " work from the notepad ", " implement the notepad ", " implement what's in the notepad ",
        " use the notes ", " use our notes ", " use the notepad to ", " use the notepad as ",
        " use what's in the notepad ", " use what is in the notepad ", " use what we noted ",
    ]

    /// Fallback when the composer cannot answer: the notepad is the task.
    public static func brief(words: String, notepad: String) -> String {
        let pad = notepad.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = pad.count > briefCharacterLimit ? String(pad.prefix(briefCharacterLimit)) + "…" : pad
        return "Work from the board's notepad. It holds what the person wants built or done.\n\n"
            + clipped + "\n\nThe person said: " + words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Writes down what the person pointed at, reading what the voice model was given (which carries an agent's report).
    public static var draftKind: DocumentKind {
        let note = DocumentKind.note
        return DocumentKind(
            id: note.id, displayName: note.displayName, spokenDescription: note.spokenDescription,
            sections: note.sections,
            draft: DocumentKind.DraftRecipe(instructions: draftInstructions,
                                            reads: [.conversation, .anchored, .assembledContext]),
            send: note.send, sendLabel: note.sendLabel)
    }

    /// The draft writes only content, never "Person requested opening a notepad."
    static let draftInstructions = """
    You write the first lines of a notepad: a page where a person keeps ideas, lists and decisions while they talk with a voice assistant. The person's request (the "Current request" and the person's last message) is an instruction to you, not content. Never write about the request, the person or the notepad itself: no lines such as "Person requested opening a notepad", "The person asked to create a list" or "List topic described as …", and no remark that something was cut off or incomplete.

    Write only content, in one of three ways:
    1. The person named content in their request: a list and its topic, items, a decision or wording. Write that content. A list's topic becomes a short "### " heading in the person's terms (for "create a list of experiential ideas": ### Experiential ideas), with each item they said as a bullet under it. A topic they had not finished saying is written as far as they said it. No items said: the heading alone.
    2. The person pointed back at the conversation or the board ("keep a note of this", "note that down", "keep track of everything"). Write down what they pointed at: the approach taken or agreed, decisions, agreed wording (quoted exactly), requirements and open ideas. When they point at something an agent did, write down how it was done, as far as the conversation and reference material say.
    3. The person named no content ("open a notepad", "start a notepad"). Reply with only the line "## Notes" and nothing under it.

    Write Markdown under the heading Notes, as short bullets, one fact each. Keep their words and terms. Use only what the person said, the conversation or the reference material; do not add advice, ideas or plans of your own. Leave out small talk and anything the person rejected. At most \(draftWordLimit) words.
    """
}
