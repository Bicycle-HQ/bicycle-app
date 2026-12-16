import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Decide

public protocol JevAsking: Sendable {
    /// Not failed in the last 30 s.
    var isAvailable: Bool { get }
    func markUnavailable()
    /// Throws on any failure and leaves the availability alone.
    func ask<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any], questions: [String: Any],
                          timeout: TimeInterval,
                          decode: @Sendable ([String: Any]) throws -> T) async throws -> T
    /// On any failure but a cancel the route is marked down and `fallback` answers.
    func decideAnswer<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any],
                                   questions: [String: Any], timeout: TimeInterval,
                                   decode: @Sendable ([String: Any]) throws -> T,
                                   fallback: @Sendable () async throws -> T) async throws -> (value: T, fromJev: Bool)
    func isCancellation(_ error: any Error) -> Bool
}

extension JevAsking {
    public func isCancellation(_ error: any Error) -> Bool {
        Task.isCancelled || error is CancellationError
    }
}

public struct NoJev: JevAsking {
    public init() {}
    public var isAvailable: Bool { false }
    public func markUnavailable() {}
    public func ask<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any], questions: [String: Any],
                                 timeout: TimeInterval,
                                 decode: @Sendable ([String: Any]) throws -> T) async throws -> T {
        throw CoreTurnRouter.RouterError.unavailable("System One is not configured")
    }
    public func decideAnswer<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any],
                                          questions: [String: Any], timeout: TimeInterval,
                                          decode: @Sendable ([String: Any]) throws -> T,
                                          fallback: @Sendable () async throws -> T) async throws -> (value: T, fromJev: Bool) {
        (try await fallback(), false)
    }
}

/// If System One is absent or down, the voice model judges in a separate tool-free call; the speaking request never classifies its own side effects.
public actor CoreTurnRouter: VoiceTurnRouting {
    public typealias Classify = @Sendable (_ instructions: String, _ message: String) async throws -> String

    public enum RouterError: LocalizedError {
        case unavailable(String)

        public var errorDescription: String? {
            switch self {
            case let .unavailable(detail): return detail
            }
        }
    }

    /// A failure on either route falls back to the voice model.
    private let jev: any JevAsking
    private let classify: Classify
    private let boardContext: (@Sendable () -> BoardContext?)?
    private let onFilesInPlay: (@Sendable ([VoiceTurnRoutingInput.FileInPlay]) -> Void)?
    private let trace: @Sendable (String) -> Void

    public init(jev: any JevAsking = NoJev(), classify: @escaping Classify,
                boardContext: (@Sendable () -> BoardContext?)? = nil,
                onFilesInPlay: (@Sendable ([VoiceTurnRoutingInput.FileInPlay]) -> Void)? = nil,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.jev = jev
        self.classify = classify
        self.boardContext = boardContext
        self.onFilesInPlay = onFilesInPlay
        self.trace = trace
    }

    // 15 s, since Bicycle gives Jev 8 s plus ~5 s fallback.
    public static let turnTimeout: TimeInterval = 15
    public static let sideCallTimeout: TimeInterval = 3.5

    // MARK: The one schema, one call per moment

    public func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        let questions = VoiceTurnAnswers.questions(moment, for: input)
        let startedAt = Date()
        switch moment {
        case .final where input.board?.placeStep != nil:
            // A part call carries no turn_kind, so it is not read as a turn. Jev alone; a failure keeps the whole island.
            guard jev.isAvailable else { throw RouterError.unavailable("Jev is not available for a part call") }
            let state = VoiceTurnAnswers.stamped(Self.turnState(input, board: boardContext?()), moment: .final)
            defer { traceMoment(.final, startedAt: startedAt, questions: questions, state: state) }
            return try await jev.ask(kind: "turn.part", operationID: input.operationID, state: state,
                                     questions: questions, timeout: Self.turnTimeout,
                                     decode: { JevAnswers(answers: VoiceTurnAnswers.normalised($0)) })
        case .final:
            // The fallback asks the voice model the same questions; the speaking call stays the sole proposer of tools.
            let board = boardContext?()
            let state = VoiceTurnAnswers.stamped(Self.turnState(input, board: board), moment: .final)
            defer { traceMoment(.final, startedAt: startedAt, questions: questions, state: state) }
            let (answers, fromJev) = try await jev.decideAnswer(
                kind: "turn", operationID: input.operationID, state: state,
                questions: questions, timeout: Self.turnTimeout,
                decode: { try VoiceTurnAnswers.turnAnswers($0) },
                fallback: { try await self.fallbackAnswers(input, board: board) })
            trace("turn router source=\(fromJev ? "jev" : "voice-fallback")"
                  + (input.operationID.map { " op=\($0)" } ?? "") + " " + answers.traceReason)
            return answers
        case .pause:
            // Jev alone; a failure does not mark Jev down, so the final call is unaffected.
            guard jev.isAvailable else { throw RouterError.unavailable("Jev is not available for a pause call") }
            let state = VoiceTurnAnswers.stamped(Self.turnState(input, board: boardContext?()), moment: .pause)
            defer { traceMoment(.pause, startedAt: startedAt, questions: questions, state: state) }
            return try await jev.ask(kind: "turn.pause", operationID: input.operationID, state: state,
                                     questions: questions, timeout: Self.turnTimeout,
                                     decode: { try VoiceTurnAnswers.turnAnswers($0) })
        case .early:
            guard jev.isAvailable else { return nil }
            let state = VoiceTurnAnswers.stamped(
                Self.withBoard(VoiceTurnAnswers.earlyState(input), input, board: boardContext?()), moment: .early)
            defer { traceMoment(.early, startedAt: startedAt, questions: questions, state: state) }
            return try await jev.ask(kind: "turn.early", operationID: input.operationID, state: state,
                                     questions: questions, timeout: Self.sideCallTimeout,
                                     decode: { JevAnswers(answers: VoiceTurnAnswers.normalised($0)) })
        case .explain:
            // Jev only, beside the voice; a failure does not mark Jev down.
            guard jev.isAvailable else { return nil }
            let state = VoiceTurnAnswers.stamped(Self.turnState(input, board: boardContext?()), moment: .explain)
            defer { traceMoment(.explain, startedAt: startedAt, questions: questions, state: state) }
            return try await jev.ask(kind: "turn.explain", operationID: input.operationID, state: state,
                                     questions: questions, timeout: Self.sideCallTimeout,
                                     decode: { JevAnswers(answers: VoiceTurnAnswers.normalised($0)) })
        case .post:
            guard jev.isAvailable else { return nil }
            let state = VoiceTurnAnswers.stamped(
                Self.withBoard(VoiceTurnAnswers.postAnswerState(input), input, board: boardContext?()), moment: .post)
            defer { traceMoment(.post, startedAt: startedAt, questions: questions, state: state) }
            return try await jev.ask(kind: "turn.post", operationID: input.operationID, state: state,
                                     questions: questions, timeout: Self.sideCallTimeout,
                                     decode: { JevAnswers(answers: VoiceTurnAnswers.normalised($0)) })
        }
    }

    // MARK: The early final call

    /// No fallback and no down mark, since Decide may never use it.
    public func jevFinalEarly(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        guard jev.isAvailable else { throw RouterError.unavailable("Jev is not available for an early final call") }
        let questions = VoiceTurnAnswers.questions(.final, for: input)
        let startedAt = Date()
        let state = VoiceTurnAnswers.stamped(Self.turnState(input, board: boardContext?()), moment: .final)
        defer { traceMoment(.final, startedAt: startedAt, questions: questions, state: state) }
        let answers = try await jev.ask(kind: "turn", operationID: input.operationID, state: state,
                                        questions: questions, timeout: Self.turnTimeout,
                                        decode: { try VoiceTurnAnswers.turnAnswers($0) })
        trace("turn router source=jev early" + (input.operationID.map { " op=\($0)" } ?? "")
              + " " + answers.traceReason)
        return answers
    }

    /// Jev is marked down (unless already unavailable) and the voice model answers.
    public func finalAfterEarlyFailed(_ input: VoiceTurnRoutingInput, error: any Error) async throws -> JevAnswers? {
        if !(error is RouterError) {
            jev.markUnavailable()
            trace("jev turn failed — \(error.localizedDescription); using voice fallback")
        }
        let answers = try await fallbackAnswers(input, board: boardContext?())
        trace("turn router source=voice-fallback" + (input.operationID.map { " op=\($0)" } ?? "")
              + " " + answers.traceReason)
        return answers
    }

    // MARK: Files in play

    /// Only Jev scores files; a file it does not answer for is kept; a failure marks Jev down for
    /// 30 s.
    public func routeFiles(_ input: VoiceTurnRoutingInput) async throws -> [String: Double] {
        if !input.filesInPlay.isEmpty { onFilesInPlay?(input.filesInPlay) }
        guard !input.filesInPlay.isEmpty, jev.isAvailable else { return [:] }
        let state = Self.turnState(input, board: boardContext?())
            .merging(VoiceTurnAnswers.fileScoringState(input)) { _, scoring in scoring }
        let files = input.filesInPlay
        let probabilities: [String: Double]
        do {
            probabilities = try await jev.ask(kind: "files", operationID: input.operationID, state: state,
                                              questions: VoiceTurnAnswers.fileQuestions(files),
                                              timeout: Self.turnTimeout,
                                              decode: { VoiceTurnAnswers.fileProbabilities($0, files: files) })
        } catch {
            if !jev.isCancellation(error) { jev.markUnavailable() }
            trace("file router source=jev failed — \(error.localizedDescription); files in play kept")
            throw error
        }
        trace("file router files " + input.filesInPlay.map { file in
            "\(file.path)=\(probabilities[file.id].map { String(format: "%.2f", $0) } ?? "unanswered")"
        }.joined(separator: " "))
        return probabilities
    }

    /// Jev only; a failure does not mark Jev down: the island is written either way.
    public func routePassages(_ input: VoiceTurnRoutingInput) async throws -> [String: Double] {
        guard !input.passages.isEmpty, jev.isAvailable else { return [:] }
        let startedAt = Date()
        let questions = VoiceTurnAnswers.passageQuestions(input.passages)
        let state = VoiceTurnAnswers.stamped(
            Self.withBoard(VoiceTurnAnswers.passageScoringState(input), input, board: boardContext?()), moment: .final)
        let trace = trace
        defer {
            trace("jev call passages latency=\(Int(Date().timeIntervalSince(startedAt) * 1_000))ms "
                  + "questions=\(questions.count) state_bytes=\(JevCallMoment.stateBytes(state))")
        }
        let passages = input.passages
        return try await jev.ask(kind: "turn.passages", operationID: input.operationID, state: state,
                                 questions: questions, timeout: Self.sideCallTimeout,
                                 decode: { VoiceTurnAnswers.passageProbabilities($0, passages: passages) })
    }

    // MARK: Helpers

    private func traceMoment(_ moment: JevCallMoment, startedAt: Date, questions: [String: Any],
                             state: [String: Any]) {
        trace(JevCallMoment.traceLine(
            moment, latencyMilliseconds: Int(Date().timeIntervalSince(startedAt) * 1_000),
            questions: questions.count, stateBytes: JevCallMoment.stateBytes(state)))
    }

    private func traceFallbackLatency(kind: String, startedAt: Date, outcome: String) {
        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1_000)
        trace("voice router fallback \(kind) latency=\(elapsedMilliseconds)ms outcome=\(outcome)")
    }

    public static func turnState(_ input: VoiceTurnRoutingInput, board: BoardContext?) -> [String: Any] {
        board.map { VoiceTurnAnswers.turnState(input, board: $0) } ?? VoiceTurnAnswers.turnState(input)
    }

    /// Every call in a turn gets the same context.
    public static func withBoard(_ state: [String: Any], _ input: VoiceTurnRoutingInput,
                                 board: BoardContext?) -> [String: Any] {
        board.map { VoiceTurnAnswers.addingBoard(state, input, board: $0) } ?? state
    }

    private func fallbackAnswers(_ input: VoiceTurnRoutingInput, board: BoardContext?) async throws -> JevAnswers {
        let questions = VoiceTurnAnswers.questions(.final, for: input)
        let state = VoiceTurnAnswers.stamped(Self.turnState(input, board: board), moment: .final)
        let startedAt = Date()
        do {
            let text = try await classify(
                VoiceTurnAnswers.fallbackInstructions(for: questions),
                String(decoding: try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
                       as: UTF8.self))
            let answers = try VoiceTurnAnswers.turnAnswers(VoiceTurnAnswers.jsonObject(in: text))
            traceFallbackLatency(kind: "turn", startedAt: startedAt, outcome: "ok")
            return answers
        } catch {
            traceFallbackLatency(kind: "turn", startedAt: startedAt, outcome: "failed")
            throw error
        }
    }

    // MARK: The default fallback call

    /// Traced as `classifier.turnRouter`, as the Mac's `ClassifierCall` is.
    public static func modelClassifier(models: any ModelCalling,
                                       route: @escaping @Sendable () -> (credential: VoiceCredential, model: String),
                                       authorize: ModelCall.Authorize? = nil) -> Classify {
        { instructions, message in
            let (credential, model) = route()
            let request = try VoiceRequest.buildClassifierRequest(
                credential: credential, model: model, instructions: instructions, message: message,
                purpose: "classifier")
            let result = await ModelTrace.$purpose.withValue("classifier") {
                await ModelTrace.$fallbackFrom.withValue("jev") {
                    await models.call(ModelCall(request: request, wireFormat: credential.wireFormat,
                                                authorize: authorize))
                }
            }
            switch result {
            case let .success(reply): return reply.text
            case let .failure(failure): throw failure
            }
        }
    }
}
