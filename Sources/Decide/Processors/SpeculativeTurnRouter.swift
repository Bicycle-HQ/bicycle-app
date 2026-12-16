import Foundation
import Base
import VoiceTurn

/// Sends partial transcripts to Jev with the pause questions to build the pause plan. A partial
/// goes when it has new words, and every second partial anyway; a late or stale answer is dropped.
public actor SpeculativeTurnRouter {
    public typealias Ask = @Sendable (VoiceTurnRoutingInput) async throws -> JevAnswers?

    public struct Answer: Sendable, Equatable {
        public let operationID: UUID?
        public let partial: String
        /// Jev's answers on the partial; `nil` when it answered nothing.
        public let answers: JevAnswers?
        public let latencyMilliseconds: Int
        public let landedAt: ContinuousClock.Instant
    }

    /// Absent means on.
    public static let storageKey = "speculativeJev"

    /// Only an explicit "false", "0" or "no" turns it off.
    public static func isOn(stored: String?) -> Bool {
        guard let stored else { return true }
        return !["false", "0", "no"].contains(stored.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static let traceCharacters = 80

    private let ask: Ask
    private let trace: @Sendable (String) -> Void
    /// Only answers that landed in their own turn and were the newest; failed and stale calls are not passed on.
    private let onAnswer: (@Sendable (Answer) async -> Void)?
    private var turn = 0
    private var partials = 0
    /// The number the next call is sent with; a higher number was sent later.
    private var nextCall = 0
    private var newestLanded = -1
    private var inFlight: [Int: (text: String, task: Task<Void, Never>)] = [:]
    private var lastAnswer: Answer?

    public init(ask: @escaping Ask, trace: @escaping @Sendable (String) -> Void,
                onAnswer: (@Sendable (Answer) async -> Void)? = nil) {
        self.ask = ask
        self.trace = trace
        self.onAnswer = onAnswer
    }

    /// Words equal to one already asked are not sent again.
    public func wants(_ partial: String) -> Bool {
        let text = Decide.normalised(partial)
        guard !text.isEmpty else { return false }
        partials += 1
        var asked = inFlight.values.map { Decide.normalised($0.text) }
        if let lastAnswer { asked.append(Decide.normalised(lastAnswer.partial)) }
        guard !asked.contains(text) else { return false }
        if partials % 2 == 0 { return true }
        let words = Set(text.split(separator: " "))
        return !asked.contains { words.isSubset(of: Set($0.split(separator: " "))) }
    }

    public func send(_ input: VoiceTurnRoutingInput) {
        let text = input.utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        start(input, text: text)
    }

    public func offer(_ input: VoiceTurnRoutingInput) {
        guard wants(input.utterance) else { return }
        send(input)
    }

    /// The pause answer takes 480–730 ms and the turn ends 400–550 ms after speech.
    public static let finalGrace: Duration = .milliseconds(300)

    /// Returns the last answer only when its partial is the final text (ignoring case, spacing, punctuation), waiting up to `grace` for an in-flight call on it. Otherwise `nil`.
    public func endTurn(final: String, grace: Duration = SpeculativeTurnRouter.finalGrace) async -> Answer? {
        let target = Decide.normalised(final)
        func matches(_ answer: Answer?) -> Bool { answer.map { Decide.normalised($0.partial) == target } ?? false }
        if !matches(lastAnswer), let call = inFlight.values.first(where: { Decide.normalised($0.text) == target }) {
            let task = call.task
            let clock = ContinuousClock()
            let started = clock.now
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await task.value }
                group.addTask { try? await sleepWithoutStalling(for: grace) }
                await group.next()
                group.cancelAll()
            }
            let waited = started.duration(to: clock.now)
            let milliseconds = waited.components.seconds * 1_000
                + waited.components.attoseconds / 1_000_000_000_000_000
            trace("speculative jev pause answer \(matches(lastAnswer) ? "taken" : "missed") after waiting "
                  + "\(milliseconds)ms for partial=\(Self.quote(call.text))")
        } else if let lastAnswer, !matches(lastAnswer) {
            trace("speculative jev pause answer dropped: partial=\(Self.quote(lastAnswer.partial)) "
                  + "is not the final=\(Self.quote(final))")
        }
        let answer = endTurn()
        return matches(answer) ? answer : nil
    }

    /// Calls still in flight belong to the old turn from here on.
    @discardableResult
    public func endTurn() -> Answer? {
        let answer = lastAnswer
        turn += 1
        partials = 0
        newestLanded = -1
        inFlight = [:]
        lastAnswer = nil
        return answer
    }

    /// Returns once no call is in flight. For tests.
    func settled() async {
        while let task = inFlight.values.first?.task {
            await task.value
        }
    }

    private func start(_ input: VoiceTurnRoutingInput, text: String) {
        let ask = self.ask
        let onAnswer = self.onAnswer
        let turn = self.turn
        let call = nextCall
        nextCall += 1
        let task = Task {
            let clock = ContinuousClock()
            let startedAt = clock.now
            let result: Result<JevAnswers?, any Error>
            do { result = .success(try await ask(input)) } catch { result = .failure(error) }
            let landedAt = clock.now
            let elapsed = startedAt.duration(to: landedAt)
            let answer = await self.finish(turn: turn, call: call, text: text, operationID: input.operationID,
                                           result: result, landedAt: landedAt,
                                           latencyMilliseconds: Int(elapsed.components.seconds * 1_000
                                               + elapsed.components.attoseconds / 1_000_000_000_000_000))
            if let answer, let onAnswer { await onAnswer(answer) }
        }
        inFlight[call] = (text, task)
    }

    /// Returns the answer only when it landed in its own turn and no newer call had landed.
    private func finish(turn answeredTurn: Int, call: Int, text: String, operationID: UUID?,
                        result: Result<JevAnswers?, any Error>,
                        landedAt: ContinuousClock.Instant, latencyMilliseconds: Int) -> Answer? {
        let quoted = Self.quote(text)
        let operation = operationID.map { " op=\($0)" } ?? ""
        guard answeredTurn == turn else {
            trace("speculative jev\(operation) stale partial=\(quoted) latency=\(latencyMilliseconds)ms; "
                  + "answered after its turn ended, ignored")
            return nil
        }
        inFlight[call] = nil
        guard call > newestLanded else {
            trace("speculative jev\(operation) stale partial=\(quoted) latency=\(latencyMilliseconds)ms; "
                  + "a newer partial was answered first, ignored")
            return nil
        }
        switch result {
        case let .success(answers):
            let answer = Answer(operationID: operationID, partial: text, answers: answers,
                                latencyMilliseconds: latencyMilliseconds, landedAt: landedAt)
            lastAnswer = answer
            newestLanded = call
            trace("speculative jev\(operation) partial=\(quoted) latency=\(latencyMilliseconds)ms "
                  + (answers?.traceReason ?? "unanswered"))
            return answer
        case let .failure(error):
            trace("speculative jev\(operation) failed partial=\(quoted) latency=\(latencyMilliseconds)ms — "
                  + error.localizedDescription)
            return nil
        }
    }
    /// For the questions both calls asked, whether the pause answer matched the final one.
    public static func comparison(_ answer: Answer?, final answers: JevAnswers?,
                                  utterance: String, decidedAt: ContinuousClock.Instant,
                                  operationID: UUID? = nil) -> String {
        let operation = (operationID ?? answer?.operationID).map { " op=\($0)" } ?? ""
        guard let answer else { return "speculative jev\(operation) compare none" }
        func match(_ same: Bool) -> String { same ? "match" : "differ" }
        let lead = answer.landedAt.duration(to: decidedAt)
        let leadMilliseconds = lead.components.seconds * 1_000
            + lead.components.attoseconds / 1_000_000_000_000_000
        let final = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let early = answer.answers
        return "speculative jev\(operation) compare "
            + "kind=\(match(early?.turnKind?.value == answers?.turnKind?.value)) "
            + "needs_work=\(match(early?.needsWork == answers?.needsWork)) "
            + "coverage=\(match(early?.contextCoverage?.value == answers?.contextCoverage?.value)) "
            + "partial_equals_final=\(answer.partial == final) "
            + "lead=\(leadMilliseconds)ms partial=\(quote(answer.partial))"
    }

    static func quote(_ text: String) -> String {
        let clipped = text.count > traceCharacters ? String(text.prefix(traceCharacters)) + "…" : text
        return "\"\(clipped)\""
    }
}
