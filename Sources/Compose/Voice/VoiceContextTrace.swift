import Crypto
import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// The per-turn dump of the context the voice model was given, with a prefix fingerprint to see whether the cacheable prefix held still. Behind `CANVAS_TRACE`.
public enum VoiceContextTrace {

    /// A whole context is tens of thousands of characters; a section's opening is enough to judge it.
    public static let sectionCap = 2_000

    /// Returns the prefix fingerprint for the next turn. A `nil` previous hash is reported as a first turn, not "unchanged".
    public static func render(assembled: VoiceContext.Assembled,
                              previousPrefixHash: String?) -> (text: String, hash: String) {
        let boundary = max(0, min(assembled.cacheablePrefixLength, assembled.prompt.count))
        let index = assembled.prompt.index(assembled.prompt.startIndex, offsetBy: boundary)
        let stable = String(assembled.prompt[..<index])
        let volatilePart = String(assembled.prompt[index...])

        let hash = fingerprint(stable)
        let comparison = switch previousPrefixHash {
        case nil: "first turn"
        case hash: "unchanged"
        default: "CHANGED"
        }

        // Counts describe what was assembled, not this trace's capped output.
        let memory = assembled.memoryVersion.map { "v=\($0)" } ?? "none"
        // Memory and summary get their own sections: they sit at the end of the stable half, past the cap of a prefix dump.
        let memoryText = assembled.memoryText
        let summarySection = assembled.summaryText
        let tailLength = (memoryText?.count ?? 0) + (summarySection?.count ?? 0)
        let headLength = max(0, stable.count - tailLength)
        let head = String(stable.prefix(headLength))
        return (
            """
            llm context detail: stable=\(stable.count) chars volatile=\(volatilePart.count) chars \
            prefix sha=\(hash) (\(comparison))
            --- preamble and repository state ---
            \(capped(head))
            --- working memory \(memory) ---
            \(capped(memoryText ?? "none"))
            --- conversation summary ---
            \(capped(summarySection ?? "none"))
            --- volatile ---
            \(capped(volatilePart))
            """,
            hash
        )
    }

    /// Twelve hex digits: read by eye turn against turn. An identity check, not a security one.
    private static func fingerprint(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    /// States how much it dropped, so nobody concludes the memory ends where the trace does.
    private static func capped(_ text: String) -> String {
        guard text.count > sectionCap else { return text }
        let cut = text.count - sectionCap
        return String(text.prefix(sectionCap)) + "… (+\(cut) chars)"
    }
}
