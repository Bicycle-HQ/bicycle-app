import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// One spoken line per answer. When an authoring job follows a look-up, the look-up's summary is held and the document's line is spoken; if the job fails, the held summary is spoken.
public struct AnswerAnnouncement: Sendable, Equatable {

    public enum Choice: String, Sendable, Equatable {
        case lookup
        case document
    }

    public enum Decision: Sendable, Equatable {
        case speak(String, chosen: Choice, run: String?)
        /// Say nothing — the document being written for `run` will carry it.
        case held(run: String)
        /// The document landed with no spoken line of its own, so the held
        /// look-up summary is spoken in its place.
        case speakHeld(String, run: String?)
        /// Say nothing: the island was built from the voice turn's own answer, and the voice already said it.
        case alreadySpoken(job: String)

        /// The sentence to say, or `nil` when this answer's line belongs to
        /// something else.
        public var line: String? {
            switch self {
            case let .speak(line, _, _): return line
            case let .speakHeld(line, _): return line
            case .held, .alreadySpoken: return nil
            }
        }

        public var trace: String {
            switch self {
            case let .speak(_, chosen, run):
                return "announcement chosen=\(chosen.rawValue) run=\(run ?? "none")"
            case let .held(run):
                return "announcement held=lookup run=\(run) — the document will speak"
            case let .speakHeld(_, run):
                return "announcement chosen=lookup run=\(run ?? "none") — document had no spoken line"
            case let .alreadySpoken(job):
                return "announcement silent job=\(job) — the voice already said the answer"
            }
        }
    }

    /// Said after the released summary when the document never arrived: a hands-free listener does not see the banner.
    public static var couldNotWriteUp: String { generalLine("line_could_not_write_up") }

    /// Said after an amendment that closed its thread of questions; the voice conversation stays open.
    public static var wholePicture: String { generalLine("line_whole_picture") }

    static func generalLine(_ role: String) -> String {
        PresentationSkillRegistry.shared.general().presentation.prompt(role) ?? ""
    }

    /// Held look-up summaries by authoring job id. Entries leak only when a board closes mid-stream; not worth a reaper.
    private var held: [String: (run: String, summary: String)] = [:]

    public init() {}

    public static func == (lhs: AnswerAnnouncement, rhs: AnswerAnnouncement) -> Bool {
        lhs.held.count == rhs.held.count
            && lhs.held.allSatisfy { key, value in
                guard let other = rhs.held[key] else { return false }
                return other.run == value.run && other.summary == value.summary
            }
    }

    /// `authoringJob` is the job started from it, so `AppModel` starts that job before deciding what to say.
    public mutating func lookupAnswered(
        run: String, spoken: String, authoringJob: String?
    ) -> Decision {
        let sentence = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let authoringJob, !sentence.isEmpty else {
            return .speak(spoken, chosen: .lookup, run: run)
        }
        held[authoringJob] = (run: run, summary: sentence)
        return .held(run: run)
    }

    /// The job's own line wins and the held summary is dropped, except when the line is only `fallbackSpoken`: then the held summary is better.
    /// `closed` appends `wholePicture`. `voiceSaid`: the job's turn record says the voice answered.
    public mutating func authoringLanded(job: String, spoken: String, closed: Bool = false,
                                         voiceSaid: Bool = false) -> Decision {
        let waiting = held.removeValue(forKey: job)
        if voiceSaid {
            return closed ? .speak(Self.wholePicture, chosen: .document, run: waiting?.run)
                          : .alreadySpoken(job: job)
        }
        let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == AuthoringRunner.fallbackSpoken, let waiting {
            return .speakHeld(closed ? waiting.summary + " " + Self.wholePicture : waiting.summary,
                              run: waiting.run)
        }
        let sentence = closed ? (spoken.isEmpty ? Self.wholePicture : spoken + " " + Self.wholePicture) : spoken
        return .speak(sentence, chosen: .document, run: waiting?.run)
    }

    /// None for a loop island (its sentence is said at the speaker button) or when the voice already answered.
    public static func landedLine(decision: Decision, spoken: String, isLoop: Bool) -> String? {
        if isLoop { return nil }
        if case .alreadySpoken = decision { return nil }
        return decision.line ?? spoken
    }

    /// Reads amendments by job id, never the last one: a later job must not inherit an earlier one's `closedByAgent`.
    public static func closedByAgent(in document: IslandDocument?, forJob jobID: String) -> Bool {
        document?.amendments.first(where: { $0.jobID == jobID })?.closedByAgent ?? false
    }

    /// A held summary is released; nil means nothing was held.
    public mutating func authoringFailed(job: String) -> Decision? {
        guard let waiting = held.removeValue(forKey: job) else { return nil }
        return .speak(waiting.summary + " " + Self.couldNotWriteUp,
                      chosen: .lookup, run: waiting.run)
    }
}
