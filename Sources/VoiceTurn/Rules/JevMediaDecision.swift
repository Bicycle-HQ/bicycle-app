import Foundation
import Base

// When a report names no medium, Jev is asked whether a narrated video of one section would help. The HTTP call is `JevMediaRouter`.

public struct JevMediaRequest: Sendable, Equatable {
    public let brief: String
    public let agentSummary: String
    public let candidates: [JevMediaDecision.Candidate]

    public init(brief: String, agentSummary: String, candidates: [JevMediaDecision.Candidate]) {
        self.brief = brief
        self.agentSummary = agentSummary
        self.candidates = candidates
    }

    /// Characters.
    public static let summaryLimit = 300

    public var state: [String: Any] {
        [
            "task": brief,
            "agent_summary": agentSummary,
            "sections": candidates.map { candidate -> [String: String] in
                [
                    "key": candidate.key,
                    "title": candidate.unit.title,
                    "kind": candidate.unit.kind.rawValue,
                    "shape": candidate.shapeName,
                    "summary": candidate.shortSummary,
                ]
            },
        ]
    }

    public var questions: [String: Any] {
        [
            JevMediaDecision.helpsKey: [
                "type": "noul",
                "instructions": "Would a short narrated video of one section give the reader intuition that the island's text and figures do not?",
                "criteria": [
                    "true": "One section is a process, journey or change over time that is easier to grasp watched and narrated than read",
                    "false": "The island's text, tables and figures already carry the answer; a video would repeat them",
                ],
            ],
            JevMediaDecision.sectionKey: [
                "type": "choice",
                "instructions": "If a video helps, which section should it be made of?",
                "criteria": Dictionary(uniqueKeysWithValues: candidates.map {
                    ($0.key, "\($0.unit.title) — \($0.unit.kind.rawValue)/\($0.shapeName) — \($0.shortSummary)")
                }),
            ],
        ]
    }
}

/// A field Jev did not return in the expected type is `nil`, which makes the decision fall back.
public struct JevMediaAnswers: Sendable, Equatable {
    public let videoHelps: Double?
    public let section: String?
    public let sectionConfidence: Double?

    public init(videoHelps: Double?, section: String?, sectionConfidence: Double?) {
        self.videoHelps = videoHelps
        self.section = section
        self.sectionConfidence = sectionConfidence
    }

    public init(json answers: [String: Any]) {
        let helps = answers[JevMediaDecision.helpsKey] as? [String: Any]
        let section = answers[JevMediaDecision.sectionKey] as? [String: Any]
        self.init(videoHelps: helps?["noul"] as? Double,
                  section: section?["choice"] as? String,
                  sectionConfidence: section?["confidence"] as? Double)
    }
}

public enum JevMediaDecision {
    /// `nil`: Jev could not be asked or did not answer.
    public typealias Ask = @Sendable (JevMediaRequest) async -> JevMediaAnswers?

    public static let helpsKey = "video_helps"
    public static let sectionKey = "video_section"
    /// `video_helps` at or above this means a video helps.
    public static let helpsThreshold = 0.5
    /// `video_section` below this confidence is not acted on.
    public static let minimumConfidence = 0.6

    public struct Candidate: Sendable, Equatable {
        public let key: String
        public let section: VideoSection

        public var unit: LookupUnit { section.unit }
        public var brief: VideoBrief { section.brief }

        var shapeName: String { unit.shape?.rawValue ?? "none" }
        var shortSummary: String { String(section.texts[0].prefix(JevMediaRequest.summaryLimit)) }
    }

    /// Keyed `unit_0`, `unit_1`, … in report order.
    public static func candidates(in units: [LookupUnit]) -> [Candidate] {
        units.compactMap(LocalMediaJudge.videoSection).enumerated().map {
            Candidate(key: "unit_\($0.offset)", section: $0.element)
        }
    }

    /// A low `video_helps` decides against a video; anything not confident returns `fallback`.
    public static func decision(
        from answers: JevMediaAnswers?, candidates: [Candidate], fallback: MediaJudgment
    ) -> MediaJudgment {
        guard let answers, let helps = answers.videoHelps else { return fallback }
        guard helps >= helpsThreshold else {
            return MediaJudgment(
                decision: .noVideo,
                scores: .init(timeOrMagnitude: 0, perspective: 0, eli5: 0, interaction: 0),
                reason: "Jev judged that no section needs a video (video_helps \(helps)).",
                source: .jev)
        }
        guard let key = answers.section,
              let confidence = answers.sectionConfidence, confidence >= minimumConfidence,
              let chosen = candidates.first(where: { $0.key == key }) else { return fallback }
        return MediaJudgment(
            decision: .intuitionVideo,
            scores: .init(timeOrMagnitude: 0, perspective: 0, eli5: 0, interaction: 0),
            reason: "Jev chose the report section \(chosen.unit.title) for a video (video_helps \(helps), confidence \(confidence)).",
            video: chosen.brief,
            source: .jev)
    }
}
