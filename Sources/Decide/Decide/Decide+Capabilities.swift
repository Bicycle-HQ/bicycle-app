import Foundation
import Base

// Web plan §4.1: a host with no `AgentRunner` never opens the agent-run loop, dispatches, or offers to; a host with no `Source` never routes to project files. The Mac is unchanged.

extension Decide {
    /// Without agents (or sources), work and background routes are not on offer, so the turn is a question to answer.
    public static func readable(_ answers: JevAnswers, by capabilities: CapabilityFlags) -> JevAnswers {
        var read = answers
        if !capabilities.hasAgents {
            if let kind = read.turnKind, kind.value == .doWork {
                read.turnKind = .init(.respond, confidence: kind.confidence)
            }
            if read.needsWork != nil { read.needsWork = 0 }
            if read.explicitBackgroundAction != nil { read.explicitBackgroundAction = 0 }
            read.taskSpecified = nil
            read.taskAction = nil
            read.openTask = nil
            read.whichTask = nil
            read.agentRunMove = nil
            // Brainstorm still runs without agents, voice only, and never hands off.
            read.agentCanStart = nil
            if let route = read.bestRoute, route.value != .openPage { read.bestRoute = nil }
            if let skill = read.skill,
               let pack = PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.workRequestSubject),
               PresentationSkill.normalisedID(pack.id) == PresentationSkill.normalisedID(skill.value) {
                read.skill = nil
            }
        }
        // A host with agents but no folders sends work straight to its runner; the loops that prepare a run in a project never open there.
        if capabilities.hasAgents, !capabilities.hasFolders {
            read.agentRunMove = nil
            read.agentCanStart = nil
            if let skill = read.skill,
               let pack = PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.workRequestSubject),
               PresentationSkill.normalisedID(pack.id) == PresentationSkill.normalisedID(skill.value) {
                read.skill = nil
            }
        }
        if !capabilities.hasSources, let source = read.answerSource, source.value == .outside {
            // Nothing to look in: the answer comes from what the model and
            // the conversation know.
            read.answerSource = .init(.model, confidence: source.confidence)
        }
        return read
    }

    /// Why `plan` cannot run on a host with `capabilities`, or `nil` when it
    /// can.
    public static func missingCapability(_ plan: TurnPlan, _ capabilities: CapabilityFlags) -> String? {
        if !capabilities.hasAgents {
            if case .work = plan.intent { return "work" }
            if plan.agentRun != nil { return "agent-run" }
            if case .send? = plan.brainstorm { return "agent-run" }
            switch plan.decision {
            case .handOff?, .runOptions?: return "agent-run"
            default: break
            }
            if plan.actions.contains(where: {
                switch $0 {
                case .dispatch, .send, .reroute: true
                default: false
                }
            }) { return "dispatch" }
            if let kind = plan.offer?.kind {
                switch kind {
                case .sendAgent, .askTask, .route, .consent, .addToTaskOrNew, .operateOnWebsite, .stopTask,
                     .lookUpInProject:
                    return "offer"
                default:
                    break
                }
            }
            if plan.boardTask != nil { return "task-route" }
        }
        if capabilities.hasAgents, !capabilities.hasFolders {
            if plan.agentRun != nil { return "agent-run" }
            if case .send? = plan.brainstorm { return "agent-run" }
            switch plan.decision {
            case .handOff?, .runOptions?: return "agent-run"
            default: break
            }
        }
        if !capabilities.hasSources, case .lookUpInProject? = plan.offer?.kind { return "project-lookup" }
        return nil
    }
}
