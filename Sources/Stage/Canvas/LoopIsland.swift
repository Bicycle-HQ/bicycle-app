import Foundation
import Base

// A loop island does not autoplay or speak on landing; its speaker button speaks the line and plays
// the loop.
public enum LoopIsland {

    /// Reads statements, never a substring: `Prose("a Loop( of sorts")` mentions the word and draws nothing.
    public static func containsLoop(_ document: String) -> Bool {
        document.split(separator: "\n", omittingEmptySubsequences: false).contains { raw in
            let line = String(raw)
            guard OpenUILang.statementID(of: line) != nil,
                  let equals = line.firstIndex(of: "=") else { return false }
            return line[line.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
                .hasPrefix("Loop(")
        }
    }

    /// `nil` keeps the one-line path. Tests the message, not the island kind.
    public static func captions(from paramsJSON: String) -> (statementID: String, captions: [String])? {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["statementId"] as? String,
              let captions = object["captions"] as? [String], !captions.isEmpty else { return nil }
        return (id, captions)
    }

    public static func statementID(from paramsJSON: String) -> String? {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["statementId"] as? String
    }

    public enum HoldReason: Sendable, Equatable {
        case bargeIn
        case speechStopped
        case replaced
        case narrationEnded

        /// Only a barge-in: the other reasons are the person moving on, so anchoring to the held frame would be wrong.
        public var anchorsHeldBlock: Bool { self == .bargeIn }
    }

    /// `frame == nil` is the leading beat: in the run but moving nothing.
    public struct FrameUtterance: Sendable, Equatable {
        public let chunk: SpeechChunk
        public let frame: Int?

        public init(chunk: SpeechChunk, frame: Int?) {
            self.chunk = chunk
            self.frame = frame
        }
    }

    /// One whole-sentence utterance per caption, behind the leading beat. Blank captions are
    /// dropped, since `SpeechQueue.enqueue` never reports on an empty chunk.
    public static func narration(for captions: [String]) -> [FrameUtterance] {
        let spoken = captions.enumerated().filter {
            !$0.element.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !spoken.isEmpty else { return [] }
        let chunks = spoken.map { SpeechChunk(text: $0.element, isMidSentence: false) }
        let withBeat = SpeechChunk.withLeadingBeat(chunks)
        // The beat goes in front and moves nothing; the rest keep their caption's index.
        let lead = withBeat.count - chunks.count
        return withBeat.enumerated().map { position, chunk in
            FrameUtterance(
                chunk: chunk,
                frame: position < lead ? nil : spoken[position - lead].offset)
        }
    }

    public static func acceptsCallback(activeGeneration: UInt64?, callbackGeneration: UInt64) -> Bool {
        activeGeneration == callbackGeneration
    }

    /// Invalidates even when statement ids happen to be reused.
    public static func replacementInvalidatesNarration(
        activeBoardID: UUID, activeIslandID: String, replacementBoardID: UUID, replacementIslandID: String
    ) -> Bool {
        activeBoardID == replacementBoardID && activeIslandID == replacementIslandID
    }

    /// Must not invalidate another loop's narration on the same board.
    public static func matchesNarration(
        boardID: UUID, islandID: String, statementID: String,
        narrationBoardID: UUID, narrationIslandID: String, narrationStatementID: String
    ) -> Bool {
        boardID == narrationBoardID
            && islandID == narrationIslandID
            && statementID == narrationStatementID
    }
}

public extension IslandAction {
    /// Handled in `AppModel.islandAction` before `FollowUpDriver`, so pressing play is not a turn.
    static let speakLineType = "speak_line"
    /// A hold, not a turn.
    static let holdLoopType = "hold_loop"
    /// Stops the current `speak_line` TTS at once. A hold, not a turn.
    static let stopLineType = "stop_line"
}
