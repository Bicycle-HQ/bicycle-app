import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import TestSupport

// A line is said at its piece's urgency (never when show-only), every notice is recorded to Activity, a
// decision piece goes to the decision handler, and notices are handled one at a time in the order they
// arrived.
private actor FakeOutlet: NoticeOutlet {
    enum Call: Equatable {
        case speak(String, Urgency)
        case record(String, Urgency, UUID?)
        case decide(String, [String], UUID?)
        case respond
        case stage([Decide.Action])
    }

    private(set) var calls: [Call] = []
    /// How long `speak` takes for a line, so a runner that does not wait for one notice before the next would
    /// say them out of order.
    private let speakDelay: [String: Duration]
    /// Whether a voice model takes an event's voice piece (Talk on).
    private let voiceLive: Bool

    init(speakDelay: [String: Duration] = [:], voiceLive: Bool = true) {
        self.speakDelay = speakDelay
        self.voiceLive = voiceLive
    }

    func speak(_ text: String, urgency: Urgency, event: Decide.Event) async {
        if let delay = speakDelay[text] { try? await Task.sleep(for: delay) }
        calls.append(.speak(text, urgency))
    }

    func record(_ text: String, urgency: Urgency, event: Decide.Event) async {
        calls.append(.record(text, urgency, event.task))
    }

    func decide(question: String, options: [String], task: UUID?) async {
        calls.append(.decide(question, options, task))
    }

    func respond(_ frame: EventVoiceFrame, urgency: Urgency, event: Decide.Event) async -> Bool {
        calls.append(.respond)
        return voiceLive
    }

    func stage(_ plan: Decide.TurnPlan, event: Decide.Event) async {
        calls.append(.stage(plan.actions))
    }

    var spoken: [String] {
        calls.compactMap { if case let .speak(text, _) = $0 { return text } else { return nil } }
    }

    var recorded: [String] {
        calls.compactMap { if case let .record(text, _, _) = $0 { return text } else { return nil } }
    }
}

@Suite("EventPlanRunner: carrying out an event's plan")
struct EventPlanRunnerTests {

    @Test("R1: a showOnly notice is recorded and never said")
    func showOnlyRecordedNotSpoken() async {
        let outlet = FakeOutlet()
        await EventPlanRunner.run(.alert("Disk is nearly full.", .showOnly), outlet: outlet)
        #expect(await outlet.calls == [.record("Disk is nearly full.", .showOnly, nil)])
    }

    @Test("R2: a notice is recorded, then said at its urgency")
    func noticeRecordedAndSpoken() async {
        let outlet = FakeOutlet()
        let task = UUID()
        let report = Decide.Report(task: task, notice: "The tests pass now.")
        await EventPlanRunner.run(.report(report, .interrupt), outlet: outlet)
        #expect(await outlet.calls == [.record("The tests pass now.", .interrupt, task),
                                       .speak("The tests pass now.", .interrupt)])
    }

    @Test("R3: a consent event's decision piece reaches the decision handler with its task")
    func decisionReachesHandler() async {
        let outlet = FakeOutlet()
        let task = UUID()
        await EventPlanRunner.run(.consent(task: task, .send, question: "Send the email to Priya?", .waitForPause),
                                  outlet: outlet)
        let calls = await outlet.calls
        #expect(calls.contains(.speak("Send the email to Priya?", .waitForPause)))
        #expect(calls.contains(.decide("Send the email to Priya?", ["Yes", "No"], task)))
    }

    @Test("R4: three notices are said one each, in arrival order, never merged")
    func threeNoticesInArrivalOrder() async {
        // The first takes longest to say: a runner that does not finish one before starting the next says
        // them out of order.
        let outlet = FakeOutlet(speakDelay: ["One.": .milliseconds(80), "Two.": .milliseconds(30)])
        let runner = EventPlanRunner(outlet: outlet)
        runner.receive(.alert("One.", .waitForPause))
        runner.receive(.alert("Two.", .waitForPause))
        runner.receive(.alert("Three.", .waitForPause))
        #expect(await waitUntil(3) { await outlet.spoken.count == 3 })
        #expect(await outlet.spoken == ["One.", "Two.", "Three."])
        #expect(await outlet.recorded == ["One.", "Two.", "Three."])
    }

    @Test("R5: a change with no line says and records nothing")
    func silentChange() async {
        let outlet = FakeOutlet()
        let address = Address(surface: "I1", part: "flow")
        await EventPlanRunner.run(.change(address, by: .localPerson, .restyled, .showOnly), outlet: outlet)
        #expect(await outlet.calls.isEmpty)
    }

    /// Since the fixed line never reads the edit back, so with no walk over the drawing nothing is said.
    @Test("R7: with no voice model to answer an edit, the highlight is shown and, with no walk, nothing said")
    func editWithNoVoiceSaysFixedLine() async {
        let outlet = FakeOutlet(voiceLive: false)
        let address = Address(surface: "sketch-1", part: "user-af")
        var board = Decide.BoardState()
        board.editNotes = [address: "The person added an arrow from A to F on the whiteboard."]
        await EventPlanRunner.run(.change(address, by: .localPerson, .added(.edge), .interrupt),
                                  outlet: outlet, board: board)
        #expect(await outlet.calls == [.respond, .stage([.show(address)])])
    }

    @Test("R8: with a voice model live, an edit's response is the model's, and no fixed line is said")
    func editWithVoiceSaysNoFixedLine() async {
        let outlet = FakeOutlet(voiceLive: true)
        let address = Address(surface: "sketch-1", part: "user-af")
        await EventPlanRunner.run(.change(address, by: .localPerson, .added(.edge), .waitForPause),
                                  outlet: outlet)
        #expect(await outlet.calls == [.respond])
    }

    @Test("R6: each event names the kind of notice it raises")
    func noticeKinds() {
        let finished = Decide.Report(task: nil, notice: "Done.")
        let failed = Decide.Report(task: nil, notice: "It failed.", outcome: .failed)
        #expect(Decide.Event.report(finished, .waitForPause).noticeKind == .agentFinished)
        #expect(Decide.Event.report(failed, .waitForPause).noticeKind == .agentFailed)
        #expect(Decide.Event.consent(task: nil, .pay, question: "Pay?", .waitForPause).noticeKind == .consent)
        #expect(Decide.Event.change(Address(surface: "I1"), by: .localPerson, .renamed, .waitForPause).noticeKind == .edit)
        #expect(Decide.Event.alert("Hm.", .interrupt).noticeKind == .alert)
    }
}

@Suite("EventUrgencyDefaults: storage and the urgencies in force", .serialized)
struct EventUrgencyStorageTests {

    @Test("S1: a changed set round-trips through its rows")
    func roundTrip() {
        var changed = Decide.EventUrgencyDefaults.shipped
        changed.urgencies[.agentFinished] = .showOnly
        changed.urgencies[.alert] = .waitForPause
        changed.urgencies[.edit] = .interrupt
        let read = Decide.EventUrgencyDefaults(rows: changed.rows)
        #expect(read == changed)
        #expect(Set(changed.rows.keys) == Set(Decide.EventUrgencyDefaults.storageKeys))
        #expect(Decide.EventUrgencyDefaults.storageKeys.count == Decide.NoticeKind.allCases.count)
    }

    @Test("S2: missing or unreadable rows are the shipped urgency")
    func unreadableRowsAreShipped() {
        #expect(Decide.EventUrgencyDefaults(rows: [:]) == .shipped)
        let key = Decide.EventUrgencyDefaults.storageKey(for: .alert)
        #expect(Decide.EventUrgencyDefaults(rows: [key: "loudly"]).urgency(for: .alert) == .interrupt)
        #expect(Decide.EventUrgencyDefaults(rows: [key: "showOnly"]).urgency(for: .alert) == .showOnly)
    }

    @Test("S3: dev mode off is the shipped set, on is the stored set")
    func effective() {
        var stored = Decide.EventUrgencyDefaults.shipped
        stored.urgencies[.consent] = .interrupt
        #expect(Decide.EventUrgencyDefaults.effective(devModeOn: false, stored: stored) == .shipped)
        #expect(Decide.EventUrgencyDefaults.effective(devModeOn: true, stored: stored) == stored)
    }

    @Test("S4: producers read the urgencies in force from one place")
    func current() {
        defer { Decide.EventUrgencyDefaults.setCurrent(.shipped) }
        #expect(Decide.EventUrgencyDefaults.current == .shipped)
        var tuned = Decide.EventUrgencyDefaults.shipped
        tuned.urgencies[.agentFinished] = .interrupt
        Decide.EventUrgencyDefaults.setCurrent(tuned)
        #expect(Decide.EventUrgencyDefaults.current == tuned)
        #expect(Decide.NoticeKind.agentFinished.currentUrgency == .interrupt)
        #expect(Decide.NoticeKind.alert.currentUrgency == .interrupt)
        #expect(Decide.NoticeKind.consent.currentUrgency == .waitForPause)
    }

    @Test("S5: an edit's response is said at the edit urgency in force (VOI-231 T6b)")
    func editUrgencyFollowsDevMode() {
        defer { Decide.EventUrgencyDefaults.setCurrent(.shipped) }
        #expect(EditResponseGate.urgency == Decide.EventUrgencyDefaults.shipped.urgency(for: .edit))
        var tuned = Decide.EventUrgencyDefaults.shipped
        tuned.urgencies[.edit] = .interrupt
        Decide.EventUrgencyDefaults.setCurrent(tuned)
        #expect(EditResponseGate.urgency == .interrupt)
        tuned.urgencies[.edit] = .showOnly
        Decide.EventUrgencyDefaults.setCurrent(tuned)
        #expect(EditResponseGate.urgency == .showOnly)
    }
}
