import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

extension LocalMediaJudge {
    public static func judge(brief: String, answer: LookupAnswer) -> MediaJudgment {
        guard let intent = answer.media else { return inferredVideo(from: answer.units) }
        switch intent.kind {
        case .none:
            return MediaJudgment(decision: .noVideo, scores: .init(timeOrMagnitude: 0, perspective: 0, eli5: 0, interaction: 0),
                                 reason: intent.reason, source: .agent)
        case .loop:
            return MediaJudgment(decision: .islandLoop, scores: .init(timeOrMagnitude: 1, perspective: 0, eli5: 0, interaction: 2),
                                 reason: intent.reason, source: .agent)
        case .video:
            let targets = answer.units.filter { intent.targetUnitTitles.contains($0.title) }
            let evidence = Array(Set(targets.flatMap(\.evidence))).sorted()
            guard !evidence.isEmpty, !intent.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return MediaJudgment(decision: .noVideo, scores: .init(timeOrMagnitude: 0, perspective: 0, eli5: 0, interaction: 0),
                                     reason: "The requested video lacks grounded targets or an essential text summary.",
                                     source: .agent)
            }
            guard targets.allSatisfy({ protectedPayload(in: $0) == nil }) else {
                return MediaJudgment(decision: .noVideo, scores: .init(timeOrMagnitude: 0, perspective: 0, eli5: 0, interaction: 2),
                                     reason: "The requested video targets a section whose reader-controlled, reveal, loop, or reference payload must remain interactive and scannable.",
                                     source: .agent)
            }
            let narration = intent.narration?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MediaJudgment(decision: .intuitionVideo, scores: .init(timeOrMagnitude: 1, perspective: 1, eli5: 0, interaction: 0),
                                 reason: intent.reason,
                                 video: VideoBrief(title: intent.title.isEmpty ? brief : intent.title,
                                                   summary: intent.summary,
                                                   narration: narration?.isEmpty == false ? narration! : intent.summary,
                                                   evidence: evidence, targetUnitTitles: targets.map(\.title)),
                                 source: .agent)
        }
    }

    private struct Scored {
        let index: Int
        let section: VideoSection
        let score: Int
        let timeScore: Int
        let perspectiveScore: Int
    }

    /// One section, because the island contract has one video slot; report order breaks ties.
    private static func inferredVideo(from units: [LookupUnit]) -> MediaJudgment {
        let candidates = units.enumerated().compactMap {
            scored(index: $0.offset, unit: $0.element)
        }
        guard let selected = candidates.max(by: {
            $0.score == $1.score ? $0.index > $1.index : $0.score < $1.score
        }) else {
            return MediaJudgment(
                decision: .noVideo,
                scores: .init(timeOrMagnitude: 0, perspective: 0, eli5: 0, interaction: 0),
                reason: "No grounded report section is a causal or temporal story without an interaction, reveal, loop, or reference payload."
            )
        }

        return MediaJudgment(
            decision: .intuitionVideo,
            scores: .init(timeOrMagnitude: selected.timeScore,
                          perspective: selected.perspectiveScore,
                          eli5: 0, interaction: 0),
            reason: "The report section \(selected.section.unit.title) is the strongest grounded causal or temporal story with no reader control to protect.",
            video: selected.section.brief
        )
    }

    private static func scored(index: Int, unit: LookupUnit) -> Scored? {
        guard let section = videoSection(unit) else { return nil }

        var score = 0
        var timeScore = 0
        var perspectiveScore = 0
        switch unit.shape {
        case .elapsed:
            score += 40; timeScore = 2
        case .stages:
            score += 32; timeScore = 2
        case .exchange:
            score += 28; timeScore = 1; perspectiveScore = 2
        case .removal:
            score += 20; perspectiveScore = 1
        case .alternatives, .parameter, .properties, .structure, nil:
            break
        }
        switch unit.kind {
        case .sequence:
            score += 24; timeScore = max(timeScore, 1); perspectiveScore = max(perspectiveScore, 1)
        case .structure where !unit.edges.isEmpty:
            score += 12; perspectiveScore = max(perspectiveScore, 1)
        default:
            break
        }
        guard score > 0 else { return nil }
        return Scored(index: index, section: section, score: score,
                      timeScore: timeScore, perspectiveScore: perspectiveScore)
    }
}

/// A renderer replaces only this statement; it never re-authors or races the rest of the island.
public enum IslandVideoBlock {
    public static let id = "intuitionVideo"

    public enum State: Sendable, Equatable {
        case pending(VideoBrief)
        case ready(VideoBrief, VideoAsset)
        case failed(VideoBrief, String)
    }

    public static func statement(for state: State) -> String {
        let title: String
        let summary: String
        let status: String
        let source: String
        let transcript: String
        let evidence: [String]
        switch state {
        case let .pending(brief):
            title = brief.title; summary = "Creating a short intuition video alongside this explanation."
            status = "pending"; source = ""; transcript = brief.narration; evidence = brief.evidence
        case let .ready(brief, asset):
            title = brief.title; summary = brief.summary
            status = "ready"; source = asset.source; transcript = asset.transcript; evidence = brief.evidence
        case let .failed(brief, reason):
            title = brief.title; summary = "Video could not be created: \(reason)"
            status = "failed"; source = ""; transcript = brief.narration; evidence = brief.evidence
        }
        let paths = "[" + evidence.map(OpenUILang.string).joined(separator: ", ") + "]"
        return OpenUILang.statement(id, "Video(\(OpenUILang.string(title)), \(OpenUILang.string(summary)), \(OpenUILang.string(status)), \(OpenUILang.string(source)), \(OpenUILang.string(transcript)), \(paths))")
    }

    public static func applying(_ state: State, to document: String) -> String {
        OpenUILang.upsertingRootChild(id, statement: statement(for: state), in: document)
    }
}
