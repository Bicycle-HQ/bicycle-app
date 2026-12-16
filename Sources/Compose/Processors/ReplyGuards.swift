import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

extension ReplyProcessor {
    /// Speech cannot be recalled, so this is traced only.
    static func claimsPersonAction(_ text: String, personEdits: Bool) -> Bool {
        guard !personEdits else { return false }
        let pattern = #"\byour (sketch|drawing|numbers|list|example|picture|diagram)\b|\byou (drew|sketched|wrote down|gave)\b"#
        return text.lowercased().range(of: pattern, options: .regularExpression) != nil
    }

    /// The walk a cut reply waits on: an island Loop walk's island, or the whiteboard teaching walk. `nil`: no walk.
    static func walkHoldingCut(_ plan: Decide.TurnPlan) -> String? {
        if plan.voiceBudget == .oneAcknowledgingLine, plan.skillSection?.walksLoop == true { return plan.skillSection?.island }
        let onWhiteboard = plan.pieces.contains { if case .whiteboard = $0.content { true } else { false } }
        return preparesTeachingWalk(plan) && plan.packWalk != nil && onWhiteboard ? PresentationSkillRegistry.whiteboardWalk : nil
    }

    /// Short sentences are left out: they could be a real reply.
    static func planSentences(_ prompt: String) -> Set<String> {
        var out: Set<String> = []
        // The rules every reply is sent with are instructions too.
        for line in (replyRules + "\n" + prompt).split(separator: "\n") {
            var text = String(line)
            if text.hasPrefix("- ") { text.removeFirst(2) }
            for sentence in SpokenShape.sentences(in: text) {
                let normalised = Decide.normalised(CueMarkers.strip(sentence))
                if normalised.split(separator: " ").count >= 4 { out.insert(normalised) }
            }
        }
        return out
    }

    /// A sentence carrying a cue marker is kept: the cue stage needs it.
    static func withoutPlanEcho(_ text: String, plan: Set<String>) -> String {
        guard !text.isEmpty, !plan.isEmpty else { return text }
        let sentences = SpokenShape.sentences(in: text)
        let kept = sentences.filter { sentence in
            let clean = CueMarkers.strip(sentence)
            return clean != sentence || !plan.contains(Decide.normalised(clean))
        }
        guard kept.count != sentences.count else { return text }
        let joined = kept.joined(separator: " ")
        return joined.isEmpty ? "" : joined + " "
    }

    /// A repeated sentence keeps its cue markers, so the view still moves.
    struct ReplyGuard: Sendable {
        enum Limit: Sendable, Equatable {
            case none
            /// At most two sentences, then one question that ends the reply.
            case gist
            case sentences(Int)

            /// A list answer on an island names its items, so it gets more than the gist's two sentences.
            static func limit(for plan: Decide.TurnPlan) -> Limit {
                // A pack's teaching opening says scene, tension and idea plus one hand-off sentence.
                if ReplyProcessor.preparesTeachingWalk(plan) {
                    guard ReplyProcessor.voiceSpeaksScene(plan) else { return .sentences(1) }
                    let gist = plan.authorSkill.flatMap({ PresentationSkillRegistry.shared.skill($0) })?
                        .presentation.gistSentences ?? 3
                    return .sentences(gist + 1)
                }
                // One sentence before an island Loop walk; the walk explains.
                if ReplyProcessor.walksIslandLoop(plan) { return .sentences(1) }
                if plan.namesListItems, plan.voiceBudget == .gistAndNudge { return .sentences(listSentences) }
                // A pack that sets its own gist length (read: kind, problem,
                // how, finding) is not cut at two.
                if plan.voiceBudget == .gistAndNudge,
                   let count = plan.authorSkill.flatMap({ PresentationSkillRegistry.shared.skill($0) })?
                       .presentation.gistSentences {
                    return .sentences(count)
                }
                return limit(for: plan.voiceBudget)
            }

            static let listSentences = 4

            /// A read reply takes the written budget (`.full`): spoken cuts never shorten it.
            static func limit(for plan: Decide.TurnPlan, reads: Bool) -> Limit {
                reads ? limit(for: .full) : limit(for: plan)
            }

            static func limit(for budget: Decide.VoiceBudget) -> Limit {
                switch budget {
                case .gistAndNudge: .gist
                case .short: .sentences(2)
                case .oneAcknowledgingLine: .sentences(1)
                case .guessMeaning, .askToRepeat, .askWhichMeant: .gist
                case .answerAndCheck: .sentences(3)
                case .full, .walk, .none: .none
                }
            }
        }
        private(set) var limit: Limit
        private(set) var cut: [String] = []
        /// Not spoken and not kept in history.
        var dropsAgentClaims = false
        private(set) var agentClaims: [String] = []
        private var kept = 0
        var keptCount: Int { kept }
        private var closed = false
        /// The last allowed sentence is held so a later question can take its place; with no question it is spoken at the end (`releaseHeld`).
        var keepsQuestion = false
        private var held: [String] = []
        private(set) var keptQuestion = false

        init(limit: Limit = .none) { self.limit = limit }

        mutating func narrow(to limit: Limit) { self.limit = limit }

        private var said: Set<String> = []
        private(set) var dropped = 0

        mutating func pass(_ text: String) -> String {
            guard !text.isEmpty else { return text }
            var out: [String] = []
            for sentence in SpokenShape.sentences(in: text) {
                if let kept = keep(sentence) { out.append(kept) }
            }
            let joined = out.joined(separator: " ")
            return joined.isEmpty ? "" : joined + " "
        }

        private mutating func keep(_ sentence: String) -> String? {
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = Decide.normalised(CueMarkers.strip(trimmed))
            guard !clean.isEmpty else { return nil }
            if dropsAgentClaims, Self.claimsAgentSent(CueMarkers.strip(trimmed)) {
                agentClaims.append(trimmed)
                let markers = Self.markers(in: trimmed)
                return markers.isEmpty ? nil : markers
            }
            guard !closed else {
                cut.append(trimmed)
                return nil
            }
            let bare = CueMarkers.strip(trimmed).trimmingCharacters(in: Self.closers)
            let question = bare.hasSuffix("?") || bare.hasSuffix("？")
            if limit == .gist, !question, kept >= 2 {
                cut.append(trimmed)
                return nil
            }
            guard said.insert(clean).inserted else {
                dropped += 1
                let markers = Self.markers(in: trimmed)
                return markers.isEmpty ? nil : markers
            }
            if keepsQuestion, case let .sentences(count) = limit {
                if question {
                    // The held sentences give way; their cue markers stay.
                    let markers = held.map(Self.markers(in:)).joined()
                    keptQuestion = !held.isEmpty
                    cut += held
                    held = []
                    kept += 1
                    closed = true
                    return markers + trimmed
                }
                if kept >= count - 1 {
                    held.append(trimmed)
                    return nil
                }
            }
            kept += 1
            switch limit {
            case .none: break
            case .gist: closed = question
            case let .sentences(count): closed = kept >= count
            }
            return trimmed
        }

        mutating func releaseHeld() -> String {
            guard !held.isEmpty else { return "" }
            let first = held.removeFirst()
            cut += held
            held = []
            kept += 1
            closed = true
            return first + " "
        }

        mutating func discardHeld() { held = [] }

        static let agentClaimPhrases = [
            "sending an agent", "send an agent", "sent an agent", "dispatching an agent",
            "dispatched an agent", "having an agent", "an agent will", "an agent is going to",
        ]

        /// A question or a negated sentence is not a claim.
        static func claimsAgentSent(_ sentence: String) -> Bool {
            let bare = sentence.trimmingCharacters(in: closers)
            if bare.hasSuffix("?") || bare.hasSuffix("？") { return false }
            let words = " " + Decide.normalised(sentence.replacingOccurrences(of: "\u{2019}", with: "'")) + " "
            if [" not ", " never ", "n't "].contains(where: words.contains) { return false }
            return agentClaimPhrases.contains { words.contains(" \($0) ") }
        }

        private static let closers = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'”’)»"))

        static func markers(in sentence: String) -> String {
            var out = ""
            var inside = false
            for character in sentence {
                if character == "⟨" { inside = true }
                if inside { out.append(character) }
                if character == "⟩" { inside = false }
            }
            return out
        }
    }
}
