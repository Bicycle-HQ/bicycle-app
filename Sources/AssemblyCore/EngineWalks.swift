import Foundation
import Base
import RuntimeCore
import Decide
import Compose
import Stage

// Island Loop walks on the web, wired as the Mac's `AppModel` wires them over one `LoopNarrator`.
// Milestone hooks (`walkPausedByTurn`, `offerWaysDeeper`, `walkStopped`) keep the protocol
// defaults: the web voice has no milestone queue.

/// The voice half of a narrated loop on the web: the live voice session's
/// speaker and history, or with the mic off the notice speaker.
@MainActor
final class EngineLoopVoice: LoopNarrationVoice {
    weak var engine: BicycleEngine?

    init(engine: BicycleEngine) { self.engine = engine }

    private var speaker: QueueSpeaker? {
        guard let engine else { return nil }
        return engine.voiceState.session?.speaker ?? engine.noticeSpeaker
    }

    private var history: ConversationHistoryStore? { engine?.voiceState.session?.history }

    /// One caption queued at a time, the frame moved as its first audio plays, and each heard
    /// caption written to the history.
    func announceIslandFrames(_ captions: [String], owner: String, onFrame: @escaping @Sendable (Int) -> Void,
                              onFinished: @escaping @Sendable () -> Void) async {
        let plan = LoopIsland.narration(for: captions)
        guard !plan.isEmpty, let speaker else {
            onFinished()
            return
        }
        let ownerGeneration = await speaker.beginOwnedRun(owner: owner)
        let history = history
        Task {
            for line in plan {
                let queuedAt = Date()
                let speaking = await speaker.start(
                    Utterance(parts: [line.chunk], owner: owner),
                    as: .announcement(.waitForPause), ownerGeneration: ownerGeneration,
                    onPartStarted: { _ in
                        guard let frame = line.frame else { return }
                        let waited = Int(Date().timeIntervalSince(queuedAt) * 1_000)
                        WalkCaptionLedger.shared.noteStarted(owner: owner, frame: frame, waitMs: waited)
                        onFrame(frame)
                    },
                    startsOnPlayedAudio: true)
                let heard = await speaking.heard()
                if line.frame != nil, let history {
                    let played = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !heard.wasCut {
                        _ = await history.appendAgent("[Canvas] " + line.chunk.text)
                        WalkCaptionLedger.shared.noteHeard(owner: owner, frame: line.frame ?? 0)
                        Trace.line("walk caption heard owner=\(owner) frame=\((line.frame ?? 0) + 1) history=whole")
                    } else if !played.isEmpty {
                        _ = await history.appendAgent("[Canvas] " + played + " (cut off)")
                        Trace.line("walk caption heard owner=\(owner) frame=\((line.frame ?? 0) + 1) history=cut"
                                   + " chars=\(played.count)")
                    } else {
                        Trace.line("walk caption not heard owner=\(owner) frame=\((line.frame ?? 0) + 1) history=none")
                    }
                }
                if heard.wasCut { break }
            }
            onFinished()
        }
    }

    /// Written to the history when a conversation is live, then said.
    func speakIslandLine(_ spoken: String) async {
        let sentence = spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AuthoringRunner.fallbackSpoken : spoken
        if let history { _ = await history.appendAgent("[Canvas] " + sentence) }
        await speaker?.start(Utterance(sentence), as: .announcement(.waitForPause))
    }

    func cancelAnnouncements(owner: String) async {
        guard let engine else { return }
        if let session = engine.voiceState.session { _ = await session.speaker.cancel(owner: owner) }
        _ = await engine.noticeSpeaker.cancel(owner: owner)
    }

    func waitForSpeechPause(owner: String) async {
        await speaker?.waitForPause(owner: owner)
    }

    func waitForAnswerHeard(owner: String) async -> (started: Bool, waitedMs: Int) {
        guard let speaker else { return (false, 0) }
        return await speaker.waitForAnswerHeard(owner: owner)
    }
}

extension BicycleEngine {
    /// The staging factory's walk hooks as the Mac sets them.
    func installWalks() {
        let narrator = loopNarrator
        let staging = staging
        let walkRegistry = walkRegistry
        // A walk is a step of the turn plan.
        staging.loopWalker = { boardID, section in
            if narrator.blocksWalk(boardID: boardID, island: section.island) {
                Trace.line("walk not restarted island=\(section.island) reason=walk already playing")
                return false
            }
            _ = PresentationSkillRegistry.shared.takeWalkOffer(walking: section.island)
            _ = PresentationSkillRegistry.shared.takeWalkPrelude(walking: section.island)
            narrator.walk(boardID: boardID, island: section.island, anchor: section.anchor,
                          scene: section.scene, continues: section.continues,
                          startsOver: section.startsOver) {
                PresentationSkillRegistry.shared.takeWalkOffer(walking: section.island)
            }
            return true
        }
        // A whiteboard walk's line heard in full is written to the live conversation's history, for
        // the board on screen only.
        staging.walkLineHeard = { [weak self] boardID, line in
            guard let self else { return }
            let board = String(boardID.uuidString.prefix(8))
            guard let session = self.voiceState.session else {
                Trace.line("walk line not written to chat board=\(board) reason=no live conversation")
                return
            }
            guard session.boardID == boardID else {
                Trace.line("walk line not written to chat board=\(board) reason=board not on screen")
                return
            }
            let history = session.history
            Task {
                _ = await history.appendAgent("[Canvas] " + line)
                Trace.line("walk line chat written board=\(board) chars=\(line.count)")
            }
        }
        // Feedback stops the board's walk.
        staging.walkStopper = { boardID, reason in
            if reason == LoopNarrator.supersededWalkReason {
                narrator.dropQueuedWalk(boardID: boardID)
                return
            }
            if let island = PresentationSkillRegistry.shared.skillIsland(board: boardID) {
                _ = PresentationSkillRegistry.shared.takeWalkOffer(walking: island)
            }
            narrator.stopWalk(boardID: boardID, reason: reason)
        }
        // A parked walk starts again or is dropped.
        staging.nextTurnStaged = { boardID, section, walks, stops in
            narrator.nextTurnStaged(boardID: boardID, section: section, walks: walks, stops: stops)
        }
        // A paused pack walk goes on after the answer.
        staging.skillTurnStaged = { [weak self] boardID, plan in
            if let walk = plan.packWalk {
                PresentationSkillRegistry.shared.notePackWalk(skill: walk.skill, subject: walk.subject, board: boardID)
            }
            let player = staging.walkPlayer(for: boardID)
            let store = walkRegistry.store(for: boardID)
            narrator.answerStaged(boardID: boardID, plan: plan, resumeWhiteboard: { root in
                _ = await player.resume(root: root)
            }, endWhiteboard: { root, reason in
                await store.end(root: root, for: .localPerson, reason: reason)
            })
            if let island = plan.videoOfIsland {
                _ = self?.followUps?.startIslandVideo(boardID: boardID, islandID: island)
            }
        }
    }
}
