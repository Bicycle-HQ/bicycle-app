import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import Work
@testable import TestSupport

// One spoken question and one decision piece; one answer wins; a minute of silence is a no; the bell keeps
// the question for a later Allow; a conditional yes counts only once the agent confirms it.

/// Records what the coordinator sent out.
@MainActor
private final class Rig {
    let coordinator: ConsentCoordinator
    var events: [Decide.Event] = []
    var taskEvents: [(TaskEvent, UUID)] = []
    var verdicts: [(String, ConsentVerdict)] = []
    var spoken: [String] = []
    var opened: [String] = []
    var settled: [ConsentCoordinator.Consent] = []
    /// Typed-lane questions written to a transcript.
    var written: [String] = []
    /// Decision pieces put straight on the island.
    var decisions: [(id: String, options: [String])] = []
    var armed: [String] = []
    /// Whether a permission request is still waiting when it is answered.
    var requestWaiting = true

    init() {
        var armedIDs: (String) -> Void = { _ in }
        coordinator = ConsentCoordinator(now: { Date(timeIntervalSince1970: 1_000) },
                                         arm: { _, id, _ in armedIDs(id) })
        armedIDs = { [unowned self] in armed.append($0) }
        coordinator.writeQuestion = { [unowned self] in written.append($0.id) }
        coordinator.showDecision = { [unowned self] consent, options in decisions.append((consent.id, options)) }
        coordinator.sendEvent = { [unowned self] in events.append($0) }
        coordinator.sendToTask = { [unowned self] event, task in taskEvents.append((event, task)) }
        coordinator.answerPermission = { [unowned self] id, verdict in
            verdicts.append((id, verdict))
            return requestWaiting
        }
        coordinator.speak = { [unowned self] line, _ in spoken.append(line) }
        coordinator.onOpened = { [unowned self] in opened.append($0.id) }
        coordinator.onSettled = { [unowned self] in settled.append($0) }
        coordinator.urgency = { .waitForPause }
        coordinator.trace = { _ in }
    }

    var answers: [TaskEvent] { taskEvents.map(\.0) }
}

@MainActor
@Suite("VOI-231 T5: consent")
struct ConsentCoordinatorTests {
    let task = UUID()

    private func agentConsent(_ rig: Rig) -> ConsentCoordinator.Consent {
        rig.coordinator.open(.agent, task: task, effect: .send, question: "Send the email to Priya?",
                             asker: "photos")
    }

    // MARK: Asking

    @Test("an agent's question becomes one voice line and one decision piece")
    func agentConsentIsOneLineAndOneDecision() async {
        let rig = Rig()
        let consent = agentConsent(rig)
        #expect(rig.events == [.consent(task: task, .send, question: "Send the email to Priya?", .waitForPause,
                                        id: consent.id)])
        #expect(rig.opened == [consent.id], "the bell row and the notification go up")

        let outlet = CountingOutlet()
        await EventPlanRunner.run(rig.events[0], outlet: outlet)
        #expect(await outlet.spoken == ["Send the email to Priya?"])
        #expect(await outlet.decisions == ["Send the email to Priya?"])
    }

    // MARK: T5b

    /// The spoken question is filed under its consent's id, so an answer on the island, the bell or a
    /// notification can cut it while it plays or waits for a pause (the app cuts by that owner when it
    /// settles).
    @Test("T5b: the spoken question is owned by its consent, and an island answer settles it")
    func questionIsOwnedByItsConsent() {
        let rig = Rig()
        let consent = agentConsent(rig)
        #expect(rig.events.first?.speechOwner == consent.id)

        #expect(rig.coordinator.answer(consent.id, granted: true, via: .island))
        #expect(rig.settled.map(\.id) == [consent.id], "settling is what cuts the question by its owner")
        #expect(Decide.Event.alert("Disk is nearly full.", .waitForPause).speechOwner == nil)
    }

    /// A typed run's question is written, not said; the decision piece, the bell and the minute are the same.
    @Test("T5b: a typed run's consent is written to its transcript, with the decision piece and the bell")
    func typedLaneConsentOpens() {
        let rig = Rig()
        let consent = rig.coordinator.open(.agent, task: task, effect: .send, question: "Send the email to Priya?",
                                           asker: "photos", lane: .typed)
        #expect(consent.lane == .typed)
        #expect(rig.events.isEmpty, "nothing is said")
        #expect(rig.written == [consent.id], "the question goes to the transcript as text")
        #expect(rig.decisions.map(\.id) == [consent.id])
        #expect(rig.decisions.first?.options == ["Yes", "No"])
        #expect(rig.opened == [consent.id], "the bell row goes up")
        #expect(rig.armed == [consent.id], "the minute runs")
        #expect(consent.expiresAt == consent.openedAt.addingTimeInterval(60))

        #expect(rig.coordinator.answer(consent.id, granted: true, via: .island))
        #expect(rig.answers == [.consentAnswer(granted: true, .send, by: WorkTask.person)])
    }

    @Test("T5b: a spoken consent shows its decision piece through the event, not straight away")
    func spokenConsentUsesTheEventPath() {
        let rig = Rig()
        let consent = agentConsent(rig)
        #expect(consent.lane == .spoken)
        #expect(rig.written.isEmpty)
        #expect(rig.decisions.isEmpty)
        #expect(rig.events.count == 1)
    }

    @Test("the timeout is one minute")
    func timeoutIsOneMinute() {
        var armed: [TimeInterval] = []
        let coordinator = ConsentCoordinator(arm: { _, _, seconds in armed.append(seconds) })
        coordinator.trace = { _ in }
        coordinator.open(.agent, task: task, effect: .pay, question: "Pay it?")
        #expect(armed == [60])
        #expect(ConsentCoordinator.timeoutSeconds == 60)
    }

    // MARK: Answering

    @Test("yes goes back to the task as consentAnswer granted true")
    func yesReachesTheTask() {
        let rig = Rig()
        let consent = agentConsent(rig)
        #expect(rig.coordinator.reply(consent.id, .yes) == .close)
        #expect(rig.answers == [.consentAnswer(granted: true, .send, by: WorkTask.person)])
        #expect(rig.taskEvents.first?.1 == task)
    }

    @Test("no goes back to the task as consentAnswer granted false")
    func noReachesTheTask() {
        let rig = Rig()
        let consent = agentConsent(rig)
        rig.coordinator.answer(consent.id, granted: false, via: .island)
        #expect(rig.answers == [.consentAnswer(granted: false, .send, by: WorkTask.person)])
    }

    @Test("the first answer wins: a button after a spoken yes changes nothing")
    func firstAnswerWins() {
        let rig = Rig()
        let consent = agentConsent(rig)
        _ = rig.coordinator.reply(consent.id, .yes)
        #expect(rig.coordinator.answer(consent.id, granted: false, via: .island) == false)
        #expect(rig.answers == [.consentAnswer(granted: true, .send, by: WorkTask.person)])
        #expect(rig.coordinator.consent(consent.id)?.state == .answered(granted: true, via: .voice))
    }

    // MARK: Timeout

    @Test("a minute of silence is a no, said once, and the bell keeps the question")
    func timeoutIsANo() {
        let rig = Rig()
        let consent = agentConsent(rig)
        rig.coordinator.timeOut(consent.id)
        rig.coordinator.timeOut(consent.id)
        #expect(rig.answers == [.consentAnswer(granted: false, .send, by: WorkTask.person)])
        #expect(rig.spoken == [ConsentCoordinator.agentTimeoutLine], "said once")
        let state = rig.coordinator.consent(consent.id)?.state
        #expect(state == .timedOut)
        #expect(state?.takesLateAnswer == true, "the bell row keeps Allow and Deny")
    }

    @Test("a later Allow from the bell sends the yes and the task resumes")
    func lateAllowFromTheBell() {
        let rig = Rig()
        let consent = agentConsent(rig)
        rig.coordinator.timeOut(consent.id)
        #expect(rig.coordinator.answer(consent.id, granted: true, via: .bell))
        #expect(rig.answers == [.consentAnswer(granted: false, .send, by: WorkTask.person),
                                .consentAnswer(granted: true, .send, by: WorkTask.person)])
        #expect(rig.coordinator.consent(consent.id)?.state.takesLateAnswer == false)
    }

    @Test("a later Deny from the bell confirms the no and sends nothing more")
    func lateDenyFromTheBell() {
        let rig = Rig()
        let consent = agentConsent(rig)
        rig.coordinator.timeOut(consent.id)
        #expect(rig.coordinator.answer(consent.id, granted: false, via: .bell))
        #expect(rig.answers.count == 1)
        #expect(rig.coordinator.consent(consent.id)?.state == .answered(granted: false, via: .bell))
    }

    // MARK: A blocked tool call (source b)

    @Test("a tool call's question goes through the same coordinator; yes allows, no denies")
    func permissionMapsYesAndNo() {
        let rig = Rig()
        rig.coordinator.open(.permission(requestID: "req-1"), task: task, effect: .other("run git push"),
                             question: "The agent on photos wants to run git push — allow?")
        rig.coordinator.open(.permission(requestID: "req-2"), task: task, effect: .other("write a.py"),
                             question: "The agent on photos wants to write a.py — allow?")
        #expect(rig.events.count == 2, "one voice line and decision piece each, through the event path")
        _ = rig.coordinator.reply("req-1", .yes)
        rig.coordinator.answer("req-2", granted: false, via: .osNotification)
        #expect(rig.verdicts.map(\.0) == ["req-1", "req-2"])
        #expect(rig.verdicts.map(\.1) == [.allow, .deny])
        #expect(rig.answers.isEmpty, "the waiting tool call takes the answer; the task is not messaged")
    }

    @Test("allow all edits is passed on only when the request offered it")
    func allowAllOnlyWhenOffered() {
        let rig = Rig()
        rig.coordinator.open(.permission(requestID: "a"), task: task, effect: .other("edit"), question: "q1",
                             offersAllowAll: true)
        rig.coordinator.open(.permission(requestID: "b"), task: task, effect: .other("edit"), question: "q2")
        _ = rig.coordinator.reply("a", .yesToAll)
        _ = rig.coordinator.reply("b", .yesToAll)
        #expect(rig.verdicts.map(\.1) == [.allowAll, .allow])
    }

    @Test("a tool call times out as a denial; a later Allow resumes the task when the request is gone")
    func permissionTimeoutThenLateAllow() {
        let rig = Rig()
        rig.coordinator.open(.permission(requestID: "req-9"), task: task, effect: .other("run deploy"),
                             question: "allow deploy?")
        rig.coordinator.timeOut("req-9")
        #expect(rig.verdicts.map(\.1) == [.timedOut])
        #expect(rig.spoken == [ConsentCoordinator.permissionTimeoutLine])

        rig.requestWaiting = false
        #expect(rig.coordinator.answer("req-9", granted: true, via: .bell))
        #expect(rig.answers == [.consentAnswer(granted: true, .other("run deploy"), by: WorkTask.person)],
                "the request is gone, so the task resumes with permission to do it")
    }

    @Test("a run that ends withdraws its open tool-call question")
    func requestClosedWithdraws() {
        let rig = Rig()
        rig.coordinator.open(.permission(requestID: "req-c"), task: task, effect: .other("x"), question: "q")
        rig.coordinator.requestClosed("req-c")
        #expect(rig.coordinator.consent("req-c")?.state == .withdrawn)
        #expect(rig.coordinator.answer("req-c", granted: true, via: .bell) == false)
    }

    // MARK: Conditional and unrelated replies

    @Test("a conditional yes goes to the agent to check, without doing the action")
    func conditionalGoesToTheAgent() {
        let rig = Rig()
        let consent = agentConsent(rig)
        let action = rig.coordinator.reply(consent.id, .conditional("only if the subject says Q3"))
        #expect(action == .close)
        #expect(rig.answers == [.consentCondition("only if the subject says Q3", .send, by: WorkTask.person)])
        let message = rig.answers.first?.messageToAgent ?? ""
        #expect(message.contains("only if the subject says Q3"))
        #expect(message.contains("Do NOT do the action"))
        #expect(message.contains("consent_condition"))
    }

    @Test("condition met: yes, the task does the action, and the evidence is said")
    func conditionMetIsYes() {
        let rig = Rig()
        let consent = agentConsent(rig)
        _ = rig.coordinator.reply(consent.id, .conditional("only if it's under $50"))
        #expect(rig.coordinator.conditionChecked(task: task, result: .init(met: true, evidence: "It's $40, under your $50.")))
        #expect(rig.answers.last == .consentAnswer(granted: true, .send, by: WorkTask.person))
        #expect(rig.spoken.last?.contains("It's $40, under your $50.") == true)
    }

    @Test("condition not met: no, said why, and the bell keeps Allow")
    func conditionNotMetIsNo() {
        let rig = Rig()
        let consent = agentConsent(rig)
        _ = rig.coordinator.reply(consent.id, .conditional("only if it's under $50"))
        rig.coordinator.conditionChecked(task: task, result: .init(met: false, evidence: "It's $80."))
        #expect(rig.answers.last == .consentAnswer(granted: false, .send, by: WorkTask.person))
        #expect(rig.spoken.last?.contains("It's $80.") == true)
        #expect(rig.coordinator.consent(consent.id)?.state.takesLateAnswer == true)
    }

    @Test("no answer about the condition is a no")
    func conditionMissingIsNo() {
        let rig = Rig()
        let consent = agentConsent(rig)
        _ = rig.coordinator.reply(consent.id, .conditional("only if it's under $50"))
        rig.coordinator.conditionChecked(task: task, result: nil)
        #expect(rig.answers.last == .consentAnswer(granted: false, .send, by: WorkTask.person))
    }

    @Test("a condition only the person can satisfy is a no; a later bell Allow is the yes")
    func personOnlyConditionIsNoThenBellAllow() {
        let rig = Rig()
        let consent = agentConsent(rig)
        _ = rig.coordinator.reply(consent.id, .conditional("only after I've read it"))
        rig.coordinator.conditionChecked(task: task,
                                         result: .init(met: false, evidence: "Only you can say you've read it."))
        #expect(rig.answers.last == .consentAnswer(granted: false, .send, by: WorkTask.person))
        #expect(rig.coordinator.consent(consent.id)?.state == .declinedOnCondition)
        #expect(rig.coordinator.answer(consent.id, granted: true, via: .bell))
        #expect(rig.answers.last == .consentAnswer(granted: true, .send, by: WorkTask.person))
    }

    @Test("a conditional yes to a tool call is a denial with Allow left in the bell")
    func conditionalToolCallIsDenied() {
        let rig = Rig()
        rig.coordinator.open(.permission(requestID: "req-k"), task: task, effect: .other("run deploy"),
                             question: "allow deploy?")
        #expect(rig.coordinator.reply("req-k", .conditional("only if tests pass")) == .close)
        #expect(rig.verdicts.map(\.1) == [.conditionUnconfirmed])
        #expect(rig.coordinator.consent("req-k")?.state.takesLateAnswer == true)
    }

    @Test("an unrelated reply is handled as a turn and the question stays open")
    func unrelatedStaysOpen() {
        let rig = Rig()
        let consent = agentConsent(rig)
        #expect(rig.coordinator.reply(consent.id, .unrelated("what's the weather")) == .handOnTurn)
        #expect(rig.coordinator.consent(consent.id)?.state == .open)
        #expect(rig.answers.isEmpty)
    }

    @Test("the island's decision piece finds its consent by question and task")
    func decisionFindsItsConsent() {
        let rig = Rig()
        let consent = agentConsent(rig)
        #expect(rig.coordinator.openConsent(question: "Send the email to Priya?", task: task)?.id == consent.id)
        _ = rig.coordinator.reply(consent.id, .no)
        #expect(rig.coordinator.openConsent(question: "Send the email to Priya?", task: task) == nil)
    }
}

/// Counts what an event's plan said and asked.
private actor CountingOutlet: NoticeOutlet {
    private(set) var spoken: [String] = []
    private(set) var decisions: [String] = []
    func speak(_ text: String, urgency: Urgency, event: Decide.Event) async { spoken.append(text) }
    func record(_ text: String, urgency: Urgency, event: Decide.Event) async {}
    func decide(question: String, options: [String], task: UUID?) async { decisions.append(question) }
    func respond(_ frame: EventVoiceFrame, urgency: Urgency, event: Decide.Event) async -> Bool { true }
}

@Suite("VOI-231 T5: consent condition in the report")
struct ConsentConditionReportTests {
    @Test("consent_condition decodes off the answer and reaches the report")
    func conditionDecodes() throws {
        let met = try LookupRunner.answer(from: [
            "spoken": "It's $40.", "detail": "checked the invoice",
            "consent_condition": ["met": true, "evidence": "It's $40, under your $50."],
        ], costUSD: nil, sessionID: nil).get()
        #expect(met.report.consentCondition == ConsentConditionResult(met: true, evidence: "It's $40, under your $50."))
        #expect(ReportBuilder.report(task: nil, answer: met).consentCondition?.met == true)

        let absent = try LookupRunner.answer(from: ["spoken": "a", "detail": "b"], costUSD: nil, sessionID: nil).get()
        #expect(absent.report.consentCondition == nil)
        #expect(LookupRunner.reportRules.contains("consent_condition"))
    }
}
