import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Regenerates a conversation's summary from all of its turns, never from a previous summary, so it does not drift. Off the conversational path, never awaited.
/// One `claude -p --json-schema` call under the person's login, bounded by the timeout. A transcript larger than one context window will need map-reduce.
public enum ConversationSummarizer {

    public enum Outcome: Sendable, Equatable {
        case recorded(ConversationSummary)
        /// No turns at all — nothing to summarise.
        case skipped(turnCount: Int)
        case failed(String)
    }

    public struct Failure: Error, Sendable, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    /// Blocking. Call from a background task, never the main actor.
    public static func regenerate(_ scope: ConversationScope,
                                  ledger: any ConversationLedger & TurnIDReading,
                                  summarise: (_ prompt: String) -> Result<String, Failure>) -> Outcome {
        let turns: [ConversationMessage]
        let newest: Int64?
        do {
            turns = try ledger.allTurns(scope)
            newest = try ledger.newestTurnID(scope)
        } catch {
            return .failed("could not read turns: \(error.localizedDescription)")
        }
        guard !turns.isEmpty, let coversThrough = newest else {
            return .skipped(turnCount: turns.count)
        }

        let text: String
        switch summarise(prompt(for: turns)) {
        case let .success(summary): text = summary
        case let .failure(failure): return .failed(failure.message)
        }

        let summary = ConversationSummary(text: text, coversThroughEventID: coversThrough)
        do { try ledger.recordSummary(scope, summary: summary) } catch {
            return .failed("summary could not be recorded: \(error.localizedDescription)")
        }
        return .recorded(summary)
    }

    public static func prompt(for turns: [ConversationMessage]) -> String {
        let transcript = turns.map { "\($0.role == .user ? "PERSON" : "CANVAS"): \($0.text)" }.joined(separator: "\n")
        return """
        Below is the full transcript of a spoken conversation between a person and Bicycle, a voice assistant that helps them understand and direct coding agents. Write a summary the assistant can read at the start of the NEXT conversation so it picks up where this one left off.

        Write for the assistant, not the person. Cover: what the person was trying to do, what was decided, what is still open, and anything the person said they wanted remembered. Prefer the person's own terms. Leave out pleasantries and anything already resolved and closed. Four to eight sentences. No headings, no lists — it is read aloud in the assistant's head, not displayed.

        Return a JSON object with one key, "summary".

        <transcript>
        \(transcript)
        </transcript>
        """
    }

    public static let schemaJSON: String = {
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["summary"],
            "properties": ["summary": ["type": "string", "minLength": 1]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: schema)
        return String(decoding: data, as: UTF8.self)
    }()

    /// The same envelope as digests (`DigestExtractor.parseDigest`).
    public static func parse(_ stdout: Data) -> String? {
        guard let top = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] else { return nil }
        let candidates: [Any?] = [top["structured_output"], top["result"], top]
        for c in candidates {
            if let dict = c as? [String: Any], let s = dict["summary"] as? String, !s.isEmpty { return s }
            if let str = c as? String, let data = str.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let s = dict["summary"] as? String, !s.isEmpty { return s }
        }
        return nil
    }
}
