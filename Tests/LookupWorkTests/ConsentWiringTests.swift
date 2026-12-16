import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// VOI-232: AppModel+Consent.swift moved into Work's `ConsentWiring`, which
// reaches the voice through `ConsentVoice` and the app's surfaces through
// `ConsentHost`. These pin what an agent's question did before the move:
// a bell row, a macOS notification and one event; and a press on the
// island's decision piece answers it and clears every surface.

@MainActor
private final class FakeConsentVoice: ConsentVoice {
    var permissions: PermissionBroker?
    var consents: ConsentCoordinator?
    var runForPermissionToken: ((String) -> WorkRun?)?
    var withdrawn: [String] = []
    func silencePermissionQuestion(_ requestID: String) {}
    func speakPermissionQuestion(_ text: String, owner: String?) async {}
    func speakNotice(_ text: String, urgency: Urgency, lane: TurnLane,
                     scope: ConversationScope?, owner: String?) async {}
    func armConsentQuestion(_ consent: ConsentCoordinator.Consent, typedScope: ConversationScope?) async -> Bool {
        false
    }
    func withdrawConsentQuestion(_ id: String) { withdrawn.append(id) }
    func announceAgentQuestion(_ question: AgentQuestion, boardID: UUID) {}
}

private final class EventLog: EventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [Decide.Event] = []
    var events: [Decide.Event] { lock.withLock { _events } }
    func receive(_ event: Decide.Event) { lock.withLock { _events.append(event) } }
}

@MainActor
private final class FakeConsentHost: ConsentHost {
    let log = EventLog()
    var eventSink: any EventSink { log }
    var posted: [SystemNotification.Plan] = []
    var withdrawnNotifications: [String] = []
    var islandMessages: [(ConsentIslandMessage, UUID, String)] = []
    func reportUrgency(for kind: Decide.NoticeKind) -> Urgency { .waitForPause }
    func postSystemNotification(_ plan: SystemNotification.Plan) { posted.append(plan) }
    func withdrawSystemNotification(identifier: String) { withdrawnNotifications.append(identifier) }
    func withdrawBanner(id: SessionNotification.ID) {}
    func sendConsentToIsland(_ message: ConsentIslandMessage, boardID: UUID, islandID: String) { islandMessages.append((message, boardID, islandID)) }
}

@MainActor
@Suite("ConsentWiring")
struct ConsentWiringTests {

    private func make() throws -> (ConsentWiring, ConsentCoordinator, SessionManager, FakeConsentVoice, FakeConsentHost) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("consent-wiring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manager = SessionManager(boardStore: BoardStore(directory: dir),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
        let consents = ConsentCoordinator(arm: { _, _, _ in })
        let voice = FakeConsentVoice()
        let host = FakeConsentHost()
        let wiring = ConsentWiring(manager: manager, consents: consents, voice: voice, host: host)
        wiring.install()
        return (wiring, consents, manager, voice, host)
    }

    @Test("preview permission on an unanchored finished run reaches its working island and accepts voice consent")
    func previewPermissionReachesWorkingIsland() async throws {
        let (wiring, consents, manager, _, host) = try make()
        defer { withExtendedLifetime(wiring) {} }
        let board = UUID()
        let run = manager.lookups.start(brief: "Run the landing page", cwd: "/repo", parentSessionID: nil,
                                       scope: .board(id: board, sessionID: "sess-1"))
        _ = await manager.lookups.answer(for: run.id)
        let request = PermissionRequest(requestID: "preview-test", toolName: "Bash", displayName: "Bash",
            input: JSONObject(["command": "pnpm dev"]), description: "pnpm dev", suggestions: [], toolUseID: "preview-test")
        let source = PermissionBroker.Source(boardName: "Landing", sessionID: run.sessionID, cwd: "/repo",
                                             briefExcerpt: run.brief, token: run.id.uuidString.lowercased())
        let decision = Task { await manager.permissions.ask(request, from: source) }
        for _ in 0..<1000 where manager.permissions.pending.isEmpty { await Task.yield() }
        let consent = try #require(consents.consents.first)
        await wiringDecision(consent, consents: consents, manager: manager, host: host, run: run, board: board)
        #expect(consents.answer(consent.id, granted: true, via: .voice))
        #expect(await decision.value == .allow)
        #expect(manager.permissions.pending.isEmpty)
        #expect(!consents.answer(consent.id, granted: true, via: .voice))
    }

    private func wiringDecision(_ consent: ConsentCoordinator.Consent, consents: ConsentCoordinator,
                                manager: SessionManager, host: FakeConsentHost, run: WorkRun, board: UUID) async {
        // The event processor normally asks the wiring to show the decision;
        // here the coordinator's surface callback exercises the same route.
        consents.showDecision(consent, ["Allow", "Deny"])
        #expect(host.islandMessages.contains { $0.1 == board && $0.2 == WorkRun.workingIslandID(for: run) })
        #expect(manager.notifications.items.contains { $0.permissionRequestID == consent.id })
    }

    @Test("install hands the broker and the coordinator to the voice")
    func installAttachesVoice() throws {
        let (_, consents, manager, voice, _) = try make()
        #expect(voice.permissions === manager.permissions)
        #expect(voice.consents === consents)
        #expect(voice.runForPermissionToken != nil)
    }

    @Test("an agent's question gets a bell row, a macOS notification and one consent event")
    func agentQuestionReachesEverySurface() throws {
        let (wiring, consents, manager, _, host) = try make()

        wiring.openAgentConsent(Decide.ConsentRequest(effect: .send, question: "Send the email?"), task: nil)

        let consent = try #require(consents.consents.first)
        #expect(consent.source == .agent)
        #expect(manager.notifications.items.contains { $0.permissionRequestID == consent.id })
        #expect(host.posted.count == 1)
        #expect(host.log.events.count == 1)
        guard case let .consent(_, _, question, _, id)? = host.log.events.first else {
            Issue.record("expected a consent event, got \(host.log.events)")
            return
        }
        #expect(question == "Send the email?")
        #expect(id == consent.id)
    }

    @Test("a press on the decision piece answers the question and clears the voice and the notification")
    func decisionPressAnswers() throws {
        let (wiring, consents, _, voice, host) = try make()
        wiring.openAgentConsent(Decide.ConsentRequest(effect: .send, question: "Send the email?"), task: nil)
        let id = try #require(consents.consents.first?.id)

        #expect(!wiring.answerConsentDecision(actionType: "open_evidence", paramsJSON: "{}"))
        #expect(wiring.answerConsentDecision(actionType: ConsentWiring.consentDecisionActionType,
                                             paramsJSON: #"{"id":"\#(id)","choice":"Yes"}"#))

        #expect(consents.consent(id)?.state == .answered(granted: true, via: .island))
        #expect(voice.withdrawn == [id])
        #expect(host.withdrawnNotifications == [SystemNotification.identifier(forRequestID: id)])
    }
}
