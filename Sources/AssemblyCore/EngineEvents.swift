import Foundation
import Base
import RuntimeCore
import Decide
import Compose
import Stage

// The web's event sink: events are planned and carried out by Decide's `EventPlanRunner`; this file
// says only where a notice goes on the web.

/// The web's `NoticeOutlet` (the Mac's `AppEventSink.Outlet`).
@MainActor
final class EngineNoticeOutlet: NoticeOutlet {
    weak var engine: BicycleEngine?

    func speak(_ text: String, urgency: Urgency, event: Decide.Event) async {
        await engine?.speakNotice(text, urgency: urgency, owner: event.speechOwner)
    }

    /// The web has no Activity; a report's history line goes to the conversation.
    func record(_ text: String, urgency: Urgency, event: Decide.Event) async {
        Trace.line("event notice urgency=\(urgency) text=\"\(text.prefix(80))\"")
        guard let engine, let boardID = engine.activeBoardID,
              let line = Self.historyLine(text, event: event) else { return }
        let scope = ConversationScope.board(id: boardID, sessionID: BicycleEngine.sessionID(for: boardID))
        do { try engine.ledger.recordTurn(scope, speaker: .agent, text: line) }
        catch { Trace.line("event notice not recorded: \(error)") }
    }

    /// `AppEventSink.historyLine`, less the brief a web report has none of.
    static func historyLine(_ text: String, event: Decide.Event) -> String? {
        guard case .report = event else { return nil }
        return "[Canvas] " + text
    }

    func decide(question: String, options: [String], task: UUID?) async {
        Trace.line("event decision not asked: the web has no consents (options=\(options.count))")
    }

    func respond(_ frame: EventVoiceFrame, urgency: Urgency, event: Decide.Event) async -> Bool {
        await engine?.respondToEvent(frame, urgency: urgency) ?? false
    }

    /// Talk off: the plan's view moves run on the board in view.
    func stage(_ plan: Decide.TurnPlan, event: Decide.Event) async {
        guard let engine else { return }
        let ran = await engine.staging.planStaging(for: engine.activeBoardID).stage(plan)
        Trace.line("event staged with no voice model, \(ran.count) action(s) ran")
    }
}

/// The decider's events, traced, then planned and carried out.
final class EngineEventSink: EventSink, @unchecked Sendable {
    let runner: EventPlanRunner

    init(runner: EventPlanRunner) { self.runner = runner }

    func receive(_ event: Decide.Event) {
        Trace.line("engine: decider event \(event)")
        runner.receive(event)
    }
}

extension BicycleEngine {
    /// The event runner over `EngineNoticeOutlet`, planning each event on the board in view.
    func installEventRunner() {
        let outlet = EngineNoticeOutlet()
        outlet.engine = self
        let staging = staging
        let runner = EventPlanRunner(outlet: outlet, board: { [weak self] _ in
            let boardID = await MainActor.run { self?.activeBoardID }
            guard let boardID else { return .empty }
            return await staging.boardStateProvider(for: boardID).boardState()
        })
        eventHost.eventSink = EngineEventSink(runner: runner)
    }

    /// A notice is said on the live voice session's speaker, or with the mic off on the notice
    /// speaker. An interrupting notice cuts the reply first.
    func speakNotice(_ text: String, urgency: Urgency, owner: String?) async {
        guard urgency != .showOnly, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let session = voiceState.session else {
            Trace.line("voice: no conversation live, speaking the notice directly")
            await noticeSpeaker.start(Utterance(text, owner: owner), as: .announcement(urgency))
            return
        }
        if urgency == .interrupt {
            Trace.line("voice: notice interrupts the reply")
            await session.speaker.interrupt()
            await session.pipeline.interrupt(reason: .replyCut)
        }
        await session.speaker.start(Utterance(text, owner: owner), as: .announcement(urgency))
    }

    /// An event's voice piece goes into the live voice pipeline after the turn in progress (at most
    /// `eventVoiceWaitCap`). `false` with no live conversation: the runner says the fixed line.
    func respondToEvent(_ frame: EventVoiceFrame, urgency: Urgency) async -> Bool {
        guard urgency != .showOnly else { return true }
        guard let session = voiceState.session else {
            Trace.line("event voice: no live conversation; the fixed line is said instead")
            return false
        }
        if urgency == .interrupt {
            Trace.line("event voice interrupts the reply")
            await session.speaker.interrupt()
            await session.pipeline.interrupt(reason: .replyCut)
        } else if urgency == .waitForPause {
            let deadline = Date().addingTimeInterval(Self.eventVoiceWaitCap)
            while voiceTurnInProgress, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            // The mic closed while it waited: the fixed line is said instead.
            guard voiceState.session === session else { return voiceState.session != nil }
        }
        let history = await session.history.messagesForRequest
        await session.pipeline.push(EventVoiceFrame(plan: frame.plan, history: history,
                                                    stillCurrent: frame.stillCurrent,
                                                    operationID: frame.operationID))
        return true
    }

    /// `VoiceModel.eventVoiceWaitCap`.
    static let eventVoiceWaitCap: TimeInterval = 30

    /// The person is speaking, or a reply is being written or played.
    var voiceTurnInProgress: Bool {
        guard voiceState.session != nil else { return false }
        if voiceState.speaking { return true }
        switch voiceState.lastState {
        case nil, .listening?, .off?: return false
        default: return true
        }
    }
}
