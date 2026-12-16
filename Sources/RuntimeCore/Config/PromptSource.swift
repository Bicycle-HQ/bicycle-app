import Base
import Foundation
import Synchronization

/// The one owner of which copy of a prompt a model call uses: the shipped one, or Bicycle Cloud's.
public enum PromptSource {
    /// Stable ids shared with `saral-backend/prompts/` (see docs/prompt-inventory.md).
    public enum ID: String, CaseIterable, Sendable {
        case islandAuthor = "island.author"
        case islandFollowUps = "island.followups"
        case jevEarly = "jev.early"
        case jevExplain = "jev.explain"
        case jevPost = "jev.post"

        /// File extension of the server copy.
        public var fileExtension: String { rawValue.hasPrefix("jev.") ? "json" : "txt" }
    }

    private static let shipped = Mutex<[String: ID]>([
        questionsText(JevAnswers.earlyQuestions): .jevEarly,
        questionsText(JevAnswers.explainQuestions): .jevExplain,
        questionsText(JevAnswers.postAnswerQuestions): .jevPost,
    ])

    /// Records `text` as the shipped copy of `id` and returns it unchanged.
    public static func local(_ id: ID, _ text: String) -> String {
        shipped.withLock { $0[text] = id }
        return text
    }

    /// The id Bicycle Cloud fills in for `text` on a request to `url`; nil keeps the shipped copy.
    public static func serverID(for text: String, url: URL?) -> ID? {
        guard let url, url.absoluteString.hasPrefix(BicycleGateway.baseURL) else { return nil }
        return shipped.withLock { $0[text] }
    }

    /// A Jev question set as the text both copies compare: sorted-key JSON.
    public static func questionsText(_ questions: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: questions, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
