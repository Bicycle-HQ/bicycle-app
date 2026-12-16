import Foundation
import Base

extension Decide {
    /// After a silent PR paste, the voice opens from the skill's `voice_paste_opening` goals; with
    /// no voice model live, nothing is said.
    static func pastePlan(_ pr: PullRequestRef, channels: ChannelRegistry) -> TurnPlan {
        var plan = TurnPlan(
            intent: .answer,
            pieces: [Piece(id: "paste-opening", channel: eventVoiceChannel(channels), content: .voice,
                           urgency: .waitForPause)],
            placement: .none, voiceBudget: .short,
            offer: Offer(asked: "", kind: .diveIntoPullRequest(pr)),
            grounding: .covered, source: .event, version: 1, actor: .localPerson)
        plan.eventContext = PresentationSkillRegistry.shared.skill(presenting: pr)?.presentation
            .prompt("voice_paste_opening", filling: pr.promptValues)
        return plan
    }

    /// A PR on the board got new commits: one short line at the next pause.
    static func pullRequestUpdatedPlan(_ pr: PullRequestRef, commits: Int, channels: ChannelRegistry) -> TurnPlan {
        noticePlan(pullRequestUpdatedLine(commits: commits), .waitForPause, to: .localPerson, channels: channels)
    }

    static func pullRequestUpdatedLine(commits: Int) -> String {
        switch commits {
        case ..<1: "This PR has new changes; I've added them."
        case 1: "1 new commit on this PR; I've added it."
        default: "\(commits) new commits on this PR; I've added them."
        }
    }
}
