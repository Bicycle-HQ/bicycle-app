/// Every explanation walks backwards from the person. One text for the voice, the author and the agents.
public enum CustomerFirst {
    public static let rule = """
        Walk backwards from the person. To explain a problem, a bug or a result, go in this order: \
        what the person did and saw, in their words; what was bad about it for them; why, one layer \
        deeper per step; how it should be, first as they would see it, then how it works. To teach \
        an idea, the example is their starting point, so it comes first. Report work as done: lead \
        with what the person asked for and what was found or changed, never a restatement of the \
        brief. Use plain words and short sentences, one idea each.
        """
}
