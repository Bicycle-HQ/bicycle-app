import Base
import Foundation
import RuntimeCore

/// The one definition of the order a voice reply's text goes through before speech: cue markers, tool markup, leading labels, recall hold, then `ShapedSpeech` or `OnlyWordsFilter`. Shared with the Bicycle server's golden fixtures.
/// The shaped state is passed in because a recall's second pass speaks into the same shape.
public struct SpokenReplyFilter: Sendable {
    public enum Step: Sendable, Equatable {
        /// Text for speech, after every filter here. Never empty.
        case speak(String)
        /// A shaped release happened: the caller may present.
        case present
        /// The text block ended (`LLMTextBlockEndFrame` downstream).
        case blockEnded
    }

    public enum ToolOutcome: Sendable, Equatable {
        /// Nothing: the stream cannot recall, is not spoken, or already
        /// named a recall.
        case ignored
        /// Another tool: what the hold kept goes on.
        case settled([Step])
        /// A recall drops the held text; with `blockEnded`, the caller ends the block after the recall.
        case recall(dropped: String, blockEnded: Bool)
    }

    private let speaking: Bool
    private let canRecall: Bool
    private var cues = CueMarkerCanonicalizer()
    private var markup = ToolMarkupStripper()
    private var labels = LeadingLabelStripper()
    private var hold: RecallTailHold?
    private var words = OnlyWordsFilter()
    public private(set) var recallNamed = false

    /// - Parameter speaking: `false` speaks nothing and sends no block end.
    public init(speaking: Bool, canRecall: Bool, holdsUnspokenTail: Bool) {
        self.speaking = speaking
        self.canRecall = canRecall
        self.hold = speaking && canRecall && holdsUnspokenTail ? RecallTailHold() : nil
    }

    public mutating func text(_ text: String, shaped: inout ShapedSpeech?) -> [Step] {
        var steps: [Step] = []
        if hold?.blockEndPending == true { steps += settle(shaped: &shaped) }
        steps += handOn(labels.feed(markup.feed(cues.feed(text))), shaped: &shaped)
        return steps
    }

    /// With text held, the end waits for the next event, which says whether a recall follows.
    public mutating func textBlockEnded(shaped: inout ShapedSpeech?) -> [Step] {
        var steps = drainStages(shaped: &shaped)
        if hold?.blockEnded() == false { return steps }
        steps += blockEnd(shaped: &shaped)
        return steps
    }

    public mutating func toolNamed(_ name: String, shaped: inout ShapedSpeech?) -> ToolOutcome {
        guard canRecall, speaking, !recallNamed else { return .ignored }
        guard name == VoiceTool.recall.name else { return .settled(settle(shaped: &shaped)) }
        recallNamed = true
        shaped?.recallNamed()
        let (held, ended) = hold?.drop() ?? ("", false)
        return .recall(dropped: held, blockEnded: ended)
    }

    public mutating func settle(shaped: inout ShapedSpeech?) -> [Step] {
        guard let (text, ended) = hold?.handOn() else { return [] }
        var steps = release(text, shaped: &shaped)
        if ended { steps += blockEnd(shaped: &shaped) }
        return steps
    }

    /// After a recall the held text is dropped; otherwise it goes on.
    public mutating func streamEnded(shaped: inout ShapedSpeech?) -> [Step] {
        if recallNamed {
            _ = labels.feed(markup.feed(cues.finish()))
            _ = labels.feed(markup.finish())
            _ = labels.finish()
            return []
        }
        return drainStages(shaped: &shaped) + settle(shaped: &shaped)
    }

    public mutating func blockEnd(shaped: inout ShapedSpeech?) -> [Step] {
        guard speaking else { return [] }
        var steps: [Step] = []
        if shaped != nil {
            steps += Self.speak(shaped?.blockEnd() ?? "")
            steps.append(.present)
        } else {
            steps += Self.speak(words.finish())
        }
        steps.append(.blockEnded)
        return steps
    }

    // MARK: - Private

    private mutating func drainStages(shaped: inout ShapedSpeech?) -> [Step] {
        var steps = handOn(labels.feed(markup.feed(cues.finish())), shaped: &shaped)
        steps += handOn(labels.feed(markup.finish()), shaped: &shaped)
        steps += handOn(labels.finish(), shaped: &shaped)
        return steps
    }

    private mutating func handOn(_ text: String, shaped: inout ShapedSpeech?) -> [Step] {
        let now = hold?.feed(text) ?? text
        return release(now, shaped: &shaped)
    }

    private mutating func release(_ text: String, shaped: inout ShapedSpeech?) -> [Step] {
        guard speaking, !text.isEmpty else { return [] }
        guard shaped != nil else { return Self.speak(words.feed(text)) }
        return Self.speak(shaped?.release(text) ?? "") + [.present]
    }

    private static func speak(_ text: String) -> [Step] {
        text.isEmpty ? [] : [.speak(text)]
    }
}

/// Kept by `ReplyProcessor` for the whole turn, across a recall's second pass.
public struct ShapedSpeech: Sendable {
    private(set) var stream = SpokenShapeStream()
    /// The plan block's sentences: one the reply repeats is not spoken.
    private(set) var planSentences: Set<String>
    private(set) var replyGuard: ReplyProcessor.ReplyGuard
    private(set) var guardedText = ""
    private(set) var words = OnlyWordsFilter()
    /// `nil` when off. The Bicycle server runs the same stage from `SpokenFilterConfig.agentClaims`.
    private(set) var agentClaims: SpokenFilterConfig.AgentClaims?
    private(set) var saidAgentClaimFallback = false
    /// Citations are data, not speech. A bracket made only of these labels is not spoken.
    public var citationLabels: [String] = []
    /// A turn that makes no picture does not speak a sentence claiming one.
    public var dropsPictureClaims: Bool {
        get { stream.dropsPictureClaims }
        set { stream.dropsPictureClaims = newValue }
    }

    init(planSentences: Set<String> = [], limit: ReplyProcessor.ReplyGuard.Limit = .none,
         agentClaims: SpokenFilterConfig.AgentClaims? = nil, keepsQuestion: Bool = false) {
        self.planSentences = planSentences
        self.replyGuard = ReplyProcessor.ReplyGuard(limit: limit)
        self.replyGuard.keepsQuestion = keepsQuestion
        let claims = agentClaims?.remove == true ? agentClaims : nil
        self.agentClaims = claims
        self.replyGuard.dropsAgentClaims = claims != nil
    }

    public init(config: SpokenFilterConfig) {
        self.init(planSentences: Set(config.planSentences), limit: .init(config.replyLimit),
                  agentClaims: config.agentClaims, keepsQuestion: config.keepsQuestion ?? false)
    }

    public mutating func release(_ text: String) -> String {
        guarded(stream.feed(text))
    }

    public mutating func blockEnd() -> String {
        guarded(stream.flush(), ending: true)
    }

    /// The rest, which is the rest of the gist when a list was held.
    public mutating func finish() -> String {
        let echoFree = ReplyProcessor.withoutPlanEcho(stream.finish(), plan: planSentences)
        // The guide tour's held sentence, when no question followed it.
        let kept = CitationMarkers.strip(replyGuard.pass(echoFree) + replyGuard.releaseHeld(), labels: citationLabels)
        guardedText += kept
        var out = words.feed(kept) + words.finish()
        // Every sentence was a false agent claim, so the fallback line is said instead.
        if let fallback = agentClaims?.fallback, !fallback.isEmpty, !saidAgentClaimFallback,
           !replyGuard.agentClaims.isEmpty, replyGuard.keptCount == 0 {
            saidAgentClaimFallback = true
            let line = fallback + " "
            guardedText += line
            out += words.feed(line) + words.finish()
        }
        return out
    }

    /// Sentences already let through are never taken back.
    mutating func narrow(to limit: ReplyProcessor.ReplyGuard.Limit) {
        replyGuard.narrow(to: limit)
    }

    public mutating func recallNamed() {
        stream.discardUnspoken()
        replyGuard.discardHeld()
        words = OnlyWordsFilter()
    }

    /// `ending`: the only-words filter resolves what it holds.
    private mutating func guarded(_ text: String, ending: Bool = false) -> String {
        let echoFree = ReplyProcessor.withoutPlanEcho(text, plan: planSentences)
        let kept = CitationMarkers.strip(replyGuard.pass(echoFree), labels: citationLabels)
        guardedText += kept
        let spoken = words.feed(kept)
        return ending ? spoken + words.finish() : spoken
    }
}

extension ReplyProcessor.ReplyGuard.Limit {
    init(_ limit: SpokenFilterConfig.ReplyLimit) {
        switch limit.kind {
        case .none: self = .none
        case .gist: self = .gist
        case .sentences: self = .sentences(limit.count ?? 0)
        }
    }

    var config: SpokenFilterConfig.ReplyLimit {
        switch self {
        case .none: .none
        case .gist: .gist
        case let .sentences(count): .sentences(count)
        }
    }
}
