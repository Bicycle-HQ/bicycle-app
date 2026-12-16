import Foundation

/// Picks a medium from the researcher's grounded report before the island is authored; never rewrites the answer.
public struct MediaJudgment: Sendable, Equatable {
    public enum Decision: String, Sendable, Equatable {
        case noVideo
        case islandLoop
        case intuitionVideo
    }

    /// `agent`: the report asked for a medium; `jev`: Jev's media answers; `local`: `LocalMediaJudge` scores.
    public enum Source: String, Sendable, Equatable {
        case agent
        case jev
        case local
    }

    public struct Scores: Sendable, Equatable {
        /// Time, order or accumulation is clearer experienced than read.
        public let timeOrMagnitude: Int
        /// A person, object or product journey makes a hidden system intuitive.
        public let perspective: Int
        public let eli5: Int
        /// A controllable island component is more useful than passive video.
        public let interaction: Int

        public init(timeOrMagnitude: Int, perspective: Int, eli5: Int, interaction: Int) {
            self.timeOrMagnitude = timeOrMagnitude
            self.perspective = perspective
            self.eli5 = eli5
            self.interaction = interaction
        }
    }

    public let decision: Decision
    public let scores: Scores
    public let reason: String
    public let video: VideoBrief?
    public let source: Source

    public init(decision: Decision, scores: Scores, reason: String, video: VideoBrief? = nil,
                source: Source = .local) {
        self.decision = decision
        self.scores = scores
        self.reason = reason
        self.video = video
        self.source = source
    }
}

/// The provider receives this, not the conversation, so it cannot invent a second explanation.
public struct VideoBrief: Sendable, Equatable, Codable {
    /// Set once Canvas accepts the media decision; the on-disk and URL namespace.
    public let jobID: String
    public let title: String
    public let summary: String
    public let narration: String
    public let evidence: [String]
    public let targetUnitTitles: [String]

    public init(jobID: String = "", title: String, summary: String, narration: String,
                evidence: [String], targetUnitTitles: [String]) {
        self.jobID = jobID
        self.title = title
        self.summary = summary
        self.narration = narration
        self.evidence = evidence
        self.targetUnitTitles = targetUnitTitles
    }

    public func assigned(to jobID: UUID) -> VideoBrief {
        VideoBrief(jobID: jobID.uuidString.lowercased(), title: title, summary: summary,
                   narration: narration, evidence: evidence, targetUnitTitles: targetUnitTitles)
    }
}

/// `source` is a renderer-produced URL, never one guessed by the authoring model.
public struct VideoAsset: Sendable, Equatable, Codable {
    public let source: String
    public let transcript: String

    public init(source: String, transcript: String) {
        self.source = source
        self.transcript = transcript
    }
}

public enum VideoRenderFailure: Error, Sendable, Equatable {
    case unavailable
    case failed(String)
}

/// A section that passed `LocalMediaJudge.videoSection`; its `brief` is the only way a section becomes a `VideoBrief`.
public struct VideoSection: Sendable, Equatable {
    public let unit: LookupUnit
    /// Prose, body, summary: trimmed, de-duplicated, never empty.
    public let texts: [String]

    public var brief: VideoBrief {
        VideoBrief(title: unit.title,
                   summary: texts[0],
                   narration: texts.joined(separator: "\n\n"),
                   evidence: Array(Set(unit.evidence)).sorted(),
                   targetUnitTitles: [unit.title])
    }

    /// Public so CanvasCore can call it across the module boundary.
    public init(unit: LookupUnit, texts: [String]) {
        self.unit = unit
        self.texts = texts
    }
}
