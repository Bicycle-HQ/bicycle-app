import Foundation

/// An offer to send an agent still awaiting yes or no: the line heard and the request a yes sends.
public struct VoicePendingOffer: Sendable, Equatable {
    public let offer: String
    public let brief: String

    public init(offer: String, brief: String) {
        self.offer = offer
        self.brief = brief
    }
}

public struct VoiceTurnRoutingInput: Sendable, Equatable {
    /// Kept out of Jev's question state; joins the decision trace to the app action.
    public let operationID: UUID?
    public let utterance: String
    public let messages: [ConversationMessage]
    public let availableContext: String
    /// As the in-flight digest wrote them, so "does this refine one of them" has something to read.
    /// `nil` when nothing runs, which answers that question on its own.
    public let runningBackgroundTasks: String?
    /// Filled only for `routeFiles` (after the reply); the turn's own call has none.
    public let filesInPlay: [FileInPlay]

    public struct FileInPlay: Sendable, Equatable {
        /// Index source id; probabilities are keyed by it.
        public let id: String
        public let path: String
        public let title: String

        public init(id: String, path: String, title: String) {
            self.id = id
            self.path = path
            self.title = title
        }
    }

    /// Highest retrieval rank first. Filled only for `routePassages`, made while the voice speaks.
    public var passages: [Passage] = []
    public static let passageLimit = 12

    public struct Passage: Sendable, Equatable {
        public let id: String
        public let source: String
        public let title: String
        public let text: String

        public init(id: String, source: String, title: String, text: String) {
            self.id = id
            self.source = source
            self.title = title
            self.text = text
        }
    }

    /// `nil` when nothing was offered; then `accepts_pending_offer` is not asked.
    public let pendingOffer: VoicePendingOffer?
    /// Filled only for `routeFiles`, which runs after the reply.
    public let reply: String?
    /// A second pass after the speaking model recalled board evidence.
    public let afterRecall: Bool
    /// `nil` when the caller has none; then the running tasks stand as one open task.
    public var board: Decide.BoardState? = nil

    /// True only when the early call was not made this turn (partial under six content words), so a
    /// short question can still start the knowledge base search.
    public var asksBoardMemory: Bool = false

    /// "Browse websites by voice" is on, so Jev is asked the browser questions.
    public var browsesWeb: Bool = false

    public init(utterance: String, messages: [ConversationMessage], availableContext: String,
                runningBackgroundTasks: String? = nil, filesInPlay: [FileInPlay] = [],
                pendingOffer: VoicePendingOffer? = nil, reply: String? = nil,
                afterRecall: Bool = false, operationID: UUID? = nil, asksBoardMemory: Bool = false) {
        self.asksBoardMemory = asksBoardMemory
        self.operationID = operationID
        self.reply = reply
        self.afterRecall = afterRecall
        self.utterance = utterance
        self.messages = messages
        self.availableContext = availableContext
        self.runningBackgroundTasks = runningBackgroundTasks
        self.filesInPlay = filesInPlay
        self.pendingOffer = pendingOffer
    }
}

/// Jev and a model-backed fallback both conform. Every call answers `JevAnswers` for its moment.
public protocol VoiceTurnRouting: Sendable {
    /// `nil` when the router does not ask at that moment.
    func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers?
    /// P(still needed) per file by source id. Runs after the reply; the reply never waits for it.
    func routeFiles(_ input: VoiceTurnRoutingInput) async throws -> [String: Double]
    /// P(needed) per passage id, from the turn's words and context, not the reply.
    func routePassages(_ input: VoiceTurnRoutingInput) async throws -> [String: Double]
    func jevFinalEarly(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers?
    func finalAfterEarlyFailed(_ input: VoiceTurnRoutingInput, error: any Error) async throws -> JevAnswers?
}

extension VoiceTurnRouting {
    // The final call starts early on the final words. Jev alone, no fallback; a failure does not mark Jev down.
    public func jevFinalEarly(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        try await jevAnswers(.final, input)
    }

    /// The early call failed and was used: mark Jev down and ask the fallback.
    public func finalAfterEarlyFailed(_ input: VoiceTurnRoutingInput, error: any Error) async throws -> JevAnswers? {
        throw error
    }

    /// None scored, so none is dropped.
    public func routeFiles(_ input: VoiceTurnRoutingInput) async throws -> [String: Double] { [:] }

    /// None scored, so only the recalled passages reach the author.
    public func routePassages(_ input: VoiceTurnRoutingInput) async throws -> [String: Double] { [:] }
}
