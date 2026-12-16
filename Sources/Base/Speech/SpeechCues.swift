import Foundation

/// Inline speech cues (`[calm]`) and Inworld tags (`<break …/>`) for expressive voices. They reach only the speech socket;
/// everything shown or kept gets `strip`. Same rule as `saral-backend/tts_engine.py`.
/// A cue is `[`, a letter, up to 118 of letters/spaces/`',_-`, `]`.
public enum SpeechCues {
    /// Takes the following space, so "is [emphasis] really" reads "is really".
    private static let cue = try! NSRegularExpression(pattern: #"\[[A-Za-z][A-Za-z ',_\-]{0,118}\] ?"#)
    /// A break takes the space after it; verbatim and say-as tags only wrap text.
    private static let tag = try! NSRegularExpression(
        pattern: #"<\s*break\b[^<>]{0,80}> ?|</?\s*verbatim\s*>|</?\s*say-as\b[^<>]{0,80}>"#,
        options: [.caseInsensitive])
    /// Left in front of punctuation by a cue removed at a sentence's end.
    private static let spaceBeforePunctuation = try! NSRegularExpression(pattern: #" +([,.;:!?])"#)

    public static func strip(_ text: String) -> String {
        guard text.contains("[") || text.contains("<") else { return text }
        let range = NSRange(text.startIndex..., in: text)
        guard cue.firstMatch(in: text, range: range) != nil || tag.firstMatch(in: text, range: range) != nil
        else { return text }
        let withoutCues = cue.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        let removed = tag.stringByReplacingMatches(
            in: withoutCues, range: NSRange(withoutCues.startIndex..., in: withoutCues), withTemplate: "")
        return spaceBeforePunctuation.stringByReplacingMatches(
            in: removed, range: NSRange(removed.startIndex..., in: removed), withTemplate: "$1")
    }
}
