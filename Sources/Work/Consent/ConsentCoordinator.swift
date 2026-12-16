import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

// One consent flow for agent consent requests and asked tool calls; answered from voice, island, bell or notification, and exactly one answer wins.
// One-minute timeout, silence is a no; the bell keeps late Allow/Deny; a conditional yes counts only once the agent confirms the condition.
// An unrelated reply is a normal turn and the question stays open; a typed run's question goes to its transcript, not the voice.

@MainActor
@Observable
public final class ConsentCoordinator {

    public enum Source: Sendable, Equatable {
        case agent
        case permission(requestID: String)
    }

    public enum State: Sendable, Equatable {
        case open
        case checkingCondition(String)
        /// A later answer from the bell is still taken.
        case timedOut
        /// A later Allow from the bell is still taken.
        case declinedOnCondition
        case answered(granted: Bool, via: ConsentRoute)
        case withdrawn

        public var takesLateAnswer: Bool {
            switch self {
            case .timedOut, .declinedOnCondition, .checkingCondition: true
            case .open, .answered, .withdrawn: false
            }
        }
    }

    public struct Consent: Identifiable, Sendable, Equatable {
        public let id: String
        public let source: Source
        public let task: UUID?
        public let effect: Effect
        public let question: String
        public let asker: String
        public let offersAllowAll: Bool
        public let openedAt: Date
        public let expiresAt: Date
        /// Lines about the question go the same way.
        public let lane: TurnLane
        public internal(set) var state: State
    }

    // MARK: - Words

    public nonisolated static let timeoutSeconds: TimeInterval = 60
    public nonisolated static let agentTimeoutLine = "No answer, so I told it to skip that and carry on."
    public nonisolated static let permissionTimeoutLine = "No answer, so I told the agent no."
    public nonisolated static let leftOpenLine = "I couldn't make out an answer. It's still in your notifications."
    public nonisolated static let checkingConditionLine = "I'll have it check that first."
    public nonisolated static let permissionConditionLine =
        "I can't check that while it waits, so I told it no for now. Allow it from notifications when it's true."

    public nonisolated static func conditionMessage(_ words: String, effect: Effect) -> String {
        "The person said yes to \(effect.spoken) on this condition: \(words). Check whether the condition "
            + "holds (or make it hold, if it is a change you were asked to make first, e.g. 'change the "
            + "subject line first'). Do NOT do the action. Report `consent_condition` with `met` true or "
            + "false and one line of `evidence`."
    }

    public nonisolated static func conditionMetLine(_ evidence: String) -> String {
        let text = ReportBuilder.firstSentence(evidence)
        return text.isEmpty ? "The condition holds, so it's going ahead." : "\(trimmedLine(text)) Going ahead."
    }

    public nonisolated static func conditionNotMetLine(_ evidence: String?) -> String {
        let text = evidence.map(ReportBuilder.firstSentence) ?? ""
        return text.isEmpty
            ? "It couldn't confirm the condition, so I told it to skip that. You can still allow it from notifications."
            : "\(trimmedLine(text)) So I told it to skip that."
    }

    private nonisolated static func trimmedLine(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        return ".!?".contains(last) ? trimmed : trimmed + "."
    }

    public nonisolated static let decisionOptions = ["Yes", "No"]

    // MARK: - State

    public private(set) var consents: [Consent] = []

    // MARK: - Outputs, set by the app

    @ObservationIgnored public var sendEvent: (Decide.Event) -> Void = { _ in }
    @ObservationIgnored public var writeQuestion: (Consent) -> Void = { _ in }
    /// A spoken question's piece comes through the event path instead.
    @ObservationIgnored public var showDecision: (Consent, [String]) -> Void = { _, _ in }
    @ObservationIgnored public var sendToTask: (TaskEvent, UUID) -> Void = { _, _ in }
    /// `false` when the request is not waiting.
    @ObservationIgnored public var answerPermission: (String, ConsentVerdict) -> Bool = { _, _ in false }
    @ObservationIgnored public var speak: (String, Consent) -> Void = { _, _ in }
    @ObservationIgnored public var onOpened: (Consent) -> Void = { _ in }
    /// The sidebar keeps its row only when `takesLateAnswer` and the question did not time out.
    @ObservationIgnored public var onSettled: (Consent) -> Void = { _ in }
    @ObservationIgnored public var urgency: () -> Urgency = { Decide.NoticeKind.consent.currentUrgency }
    @ObservationIgnored public var trace: (String) -> Void = { Trace.line($0) }

    public let timeoutSeconds: TimeInterval
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let arm: (ConsentCoordinator, String, TimeInterval) -> Void

    /// Tests pass an `arm` that records and call `timeOut` themselves.
    public init(timeoutSeconds: TimeInterval = ConsentCoordinator.timeoutSeconds,
                now: @escaping () -> Date = Date.init,
                arm: ((ConsentCoordinator, String, TimeInterval) -> Void)? = nil) {
        self.timeoutSeconds = timeoutSeconds
        self.now = now
        self.arm = arm ?? { coordinator, id, seconds in
            Task { @MainActor [weak coordinator] in
                try? await Task.sleep(nanoseconds: UInt64((seconds * 1_000_000_000).rounded()))
                coordinator?.timeOut(id)
            }
        }
    }

    public func consent(_ id: String) -> Consent? {
        consents.first { $0.id == id }
    }

    public func consent(forRequest requestID: String) -> Consent? {
        consents.last { $0.source == .permission(requestID: requestID) }
    }

    /// The decision piece carries the question and task, not the id.
    public func openConsent(question: String, task: UUID?) -> Consent? {
        consents.last { $0.state == .open && $0.question == question && $0.task == task }
    }

    public var newestOpen: Consent? { consents.last { $0.state == .open } }

    /// A typed run's question is answered in its transcript, so only spoken ones within their minute count.
    public var newestOpenSpoken: Consent? {
        let at = now()
        return consents.last { $0.state == .open && $0.lane == .spoken && at < $0.expiresAt }
    }

    // MARK: - Opening

    @discardableResult
    public func open(_ source: Source, task: UUID?, effect: Effect, question: String, asker: String = "",
                     offersAllowAll: Bool = false, lane: TurnLane = .spoken) -> Consent {
        let at = now()
        let id: String
        switch source {
        case let .permission(requestID): id = requestID
        case .agent: id = "consent-" + UUID().uuidString.lowercased()
        }
        let consent = Consent(id: id, source: source, task: task, effect: effect, question: question,
                              asker: asker, offersAllowAll: offersAllowAll, openedAt: at,
                              expiresAt: at.addingTimeInterval(timeoutSeconds), lane: lane, state: .open)
        consents.append(consent)
        trace("consent opened id=\(id) source=\(Self.describe(source)) lane=\(lane.rawValue) "
              + "task=\(task?.uuidString.lowercased() ?? "none")")
        onOpened(consent)
        switch lane {
        case .spoken:
            sendEvent(.consent(task: task, effect, question: question, urgency(), id: id))
        case .typed:
            writeQuestion(consent)
            showDecision(consent, Self.decisionOptions)
        }
        arm(self, id, timeoutSeconds)
        return consent
    }

    // MARK: - Answering

    /// Exactly one answer wins while open; after a timeout or unconfirmed condition a later answer is still taken. Returns whether it was taken.
    @discardableResult
    public func answer(_ id: String, granted: Bool, allowAll: Bool = false, via route: ConsentRoute) -> Bool {
        guard let index = consents.firstIndex(where: { $0.id == id }) else {
            trace("consent answer ignored id=\(id) via=\(route.rawValue) — unknown")
            return false
        }
        let consent = consents[index]
        switch consent.state {
        case .open:
            settle(index, granted: granted, allowAll: allowAll, via: route)
            return true
        case .timedOut, .declinedOnCondition, .checkingCondition:
            consents[index].state = .answered(granted: granted, via: route)
            trace("consent late answer id=\(id) granted=\(granted) via=\(route.rawValue)")
            if granted { deliverLateYes(consents[index]) }
            onSettled(consents[index])
            return true
        case .answered, .withdrawn:
            trace("consent answer ignored id=\(id) via=\(route.rawValue) — already settled")
            return false
        }
    }

    public func reply(_ id: String, _ reply: ConsentReply, via route: ConsentRoute = .voice) -> ConsentReplyAction {
        guard let consent = consent(id), consent.state == .open else { return .close }
        switch reply {
        case .yes:
            answer(id, granted: true, via: route)
            return .close
        case .yesToAll:
            answer(id, granted: true, allowAll: true, via: route)
            return .close
        case .no:
            answer(id, granted: false, via: route)
            return .close
        case let .conditional(words):
            return handleConditionalConsent(consent, words: words)
        case let .unrelated(words):
            return handleUnrelatedDuringConsent(consent, words: words)
        case let .unanswered(reason):
            trace("consent not answered by voice id=\(id) (\(reason)) — left open")
            speak(Self.leftOpenLine, consent)
            return .close
        }
    }

    /// A tool call cannot wait for the check, so it is denied and the bell keeps Allow.
    public func handleConditionalConsent(_ consent: Consent, words: String) -> ConsentReplyAction {
        guard let index = consents.firstIndex(where: { $0.id == consent.id }) else { return .close }
        switch consent.source {
        case .agent:
            guard let task = consent.task else {
                // Nothing to check it: no is the safe reading.
                settle(index, granted: false, via: .voice)
                return .close
            }
            consents[index].state = .checkingCondition(words)
            trace("consent conditional id=\(consent.id) — sent to the agent to check")
            sendToTask(.consentCondition(words, consent.effect, by: WorkTask.person), task)
            speak(Self.checkingConditionLine, consents[index])
            onSettled(consents[index])
        case let .permission(requestID):
            consents[index].state = .declinedOnCondition
            trace("consent conditional id=\(consent.id) — tool call denied, Allow stays in the bell")
            _ = answerPermission(requestID, .conditionUnconfirmed)
            speak(Self.permissionConditionLine, consents[index])
            onSettled(consents[index])
        }
        return .close
    }

    /// Handled as an ordinary turn; the question stays open until its minute.
    public func handleUnrelatedDuringConsent(_ consent: Consent, words: String) -> ConsentReplyAction {
        trace("consent unrelated reply id=\(consent.id) — handled as a turn, question stays open")
        return .handOnTurn
    }

    /// Met is a yes; anything else is a no, and the bell keeps Allow. Returns whether a consent was waiting.
    @discardableResult
    public func conditionChecked(task: UUID, result: ConsentConditionResult?) -> Bool {
        guard let index = consents.lastIndex(where: {
            $0.task == task && { if case .checkingCondition = $0.state { true } else { false } }($0)
        }) else { return false }
        let consent = consents[index]
        if let result, result.met {
            consents[index].state = .answered(granted: true, via: .voice)
            trace("consent condition met id=\(consent.id)")
            sendToTask(.consentAnswer(granted: true, consent.effect, by: WorkTask.person), task)
            speak(Self.conditionMetLine(result.evidence), consents[index])
        } else {
            consents[index].state = .declinedOnCondition
            trace("consent condition \(result == nil ? "unanswered" : "not met") id=\(consent.id)")
            sendToTask(.consentAnswer(granted: false, consent.effect, by: WorkTask.person), task)
            speak(Self.conditionNotMetLine(result?.evidence), consents[index])
        }
        onSettled(consents[index])
        return true
    }

    // MARK: - Timeout and withdrawal

    public func timeOut(_ id: String) {
        guard let index = consents.firstIndex(where: { $0.id == id }), consents[index].state == .open else { return }
        consents[index].state = .timedOut
        let consent = consents[index]
        trace("consent timed out id=\(id)")
        switch consent.source {
        case .agent:
            if let task = consent.task {
                sendToTask(.consentAnswer(granted: false, consent.effect, by: WorkTask.person), task)
            }
            speak(Self.agentTimeoutLine, consent)
        case let .permission(requestID):
            _ = answerPermission(requestID, .timedOut)
            speak(Self.permissionTimeoutLine, consent)
        }
        onSettled(consent)
    }

    public func requestClosed(_ requestID: String) {
        guard let index = consents.lastIndex(where: { $0.source == .permission(requestID: requestID) }),
              consents[index].state == .open else { return }
        consents[index].state = .withdrawn
        trace("consent withdrawn id=\(requestID) — the request closed")
        onSettled(consents[index])
    }

    // MARK: - Private

    private func settle(_ index: Int, granted: Bool, allowAll: Bool = false, via route: ConsentRoute) {
        consents[index].state = .answered(granted: granted, via: route)
        let consent = consents[index]
        trace("consent answered id=\(consent.id) granted=\(granted) via=\(route.rawValue)")
        switch consent.source {
        case .agent:
            if let task = consent.task {
                sendToTask(.consentAnswer(granted: granted, consent.effect, by: WorkTask.person), task)
            }
        case let .permission(requestID):
            let verdict: ConsentVerdict = granted ? (allowAll && consent.offersAllowAll ? .allowAll : .allow) : .deny
            if !answerPermission(requestID, verdict), granted, let task = consent.task {
                sendToTask(.consentAnswer(granted: true, consent.effect, by: WorkTask.person), task)
            }
        }
        onSettled(consent)
    }

    /// A tool call still waiting is allowed instead.
    private func deliverLateYes(_ consent: Consent) {
        if case let .permission(requestID) = consent.source, answerPermission(requestID, .allow) { return }
        guard let task = consent.task else { return }
        sendToTask(.consentAnswer(granted: true, consent.effect, by: WorkTask.person), task)
    }

    private nonisolated static func describe(_ source: Source) -> String {
        switch source {
        case .agent: "agent"
        case let .permission(requestID): "permission(\(requestID))"
        }
    }
}
