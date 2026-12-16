import Foundation
import Base

// Collect and rank: rules propose eligible actions; `which_action` ranks them. The top entry wins;
// under its floor its own level decides (work under its bar is answered).

extension Decide {

    public struct RankedAction: Sendable, Equatable {
        /// Every floor is an existing `Thresholds` cut-off.
        public enum Floor: String, Sendable, Equatable {
            /// No cut today: the chain's answer has no floor.
            case none
            /// `workShareAct` (0.70): the act cut of work.
            case workShareAct
            /// `workShareAsk`: the ask cut of work. An action that is itself a question to the
            /// person is taken from here.
            case workShareAsk
            /// `taskActionCut(.refine)` (0.60): words sent to a task.
            case refine
            /// `choiceConfidenceFloor` (0.50).
            case choice
            /// The combined visual score's act cut (`cuts(.visual).act`).
            case visualAct
            /// The combined island score's act cut
            /// (`cuts(.islandOrSpoken).act`).
            case islandAct
            /// `explanationFeedbackCut` (0.60).
            case explanationFeedback

            public func value(_ t: Thresholds) -> Double {
                switch self {
                case .none: 0
                case .workShareAct: t.workShareAct
                case .workShareAsk: t.workShareAsk
                case .refine: t.taskActionCut(.refine)
                case .choice: t.choiceConfidenceFloor
                case .visualAct: t.cuts(.visual).act
                case .islandAct: t.cuts(.islandOrSpoken).act
                case .explanationFeedback: t.explanationFeedbackCut
                }
            }
        }

        public let key: String
        public let label: String
        public let floor: Floor
        /// Its share counts toward the work level.
        public let startsWork: Bool
    }

    public enum ActionCatalogue {
        /// Unknown options add their probability to it; a rule with nothing to act on hands the turn here.
        public static let handBack = "answer_now"
        /// Offered on every turn: one short line for an "ok" or "thanks".
        public static let acknowledge = "acknowledge"

        public static let all: [RankedAction] = [
            // Work start.
            action("answer_now", "Asks for information or an explanation, or only replies: Bicycle answers it now and starts no work",
                   .none, work: false),
            action(acknowledge, "The person is only agreeing, thanking or confirming they heard, and there is nothing to answer or do.",
                   .choice, work: false),
            action("answer_now_go_deeper", "Wants an answer now on an island, which an agent then fills in with more",
                   .workShareAct, work: true),
            action("offer_agent", "Might want an agent to do this, but has not said so",
                   .workShareAsk, work: true),
            action("dispatch", "Wants a new agent to do this task",
                   .workShareAct, work: true),
            action("ask_task", "Wants an agent but has not said what it should do",
                   .workShareAsk, work: true),
            action("ask_brainstorm_or_one_shot", "Wants something built where it is open whether to work it out together first or have an agent do it in one go",
                   .workShareAsk, work: true),
            action("steer", "Changes how or where work already sent should be done, such as another agent or route",
                   .refine, work: true),
            action("extend_sent_work", "Adds to or changes the work just sent or just finished",
                   .refine, work: true),
            action("add_to_named_task", "Adds to or changes a task that is running, which the person names or points at",
                   .refine, work: true),
            action("send_earlier_request", "Wants the request they made earlier sent to an agent now",
                   .workShareAsk, work: true),
            action("open_brainstorm", "Wants to work out together on the board what to build, before anything is built",
                   .workShareAct, work: true),
            action("open_agent_run", "Wants a prepared agent run: a few questions first, then the agent builds it",
                   .workShareAct, work: true),
            action("open_decision", "Wants help choosing between options",
                   .choice, work: false),
            action("resume_loop", "Wants to go back to the parked brainstorm, agent run or decision",
                   .choice, work: false),
            // The live loop's own move question picks the move; this only says whether the turn is the loop's. No floor.
            action("continue_loop", "Is answering or taking part in the brainstorm, agent run or decision going on now",
                   .none, work: false),
            // Documents and briefs. Each floor is the choice floor (0.5).
            action("create_document", "Wants a new document or brief opened", .choice, work: false),
            action("focus_document", "Wants to go back to a document already open", .choice, work: false),
            action("edit_document", "Wants the document in focus changed", .choice, work: false),
            action("send_document", "Wants the brief sent to an agent", .choice, work: false),
            action("show_brief", "Wants to see the brief before anything is sent", .choice, work: false),
            action("split_brief", "Wants part of the brief moved to a new brief", .choice, work: false),
            action("notepad", "Wants the notepad opened or something written into it", .choice, work: false),
            action("attach", "Wants this attached to a brief", .choice, work: false),
            action("show", "Wants to look at something already on the board", .choice, work: false),
            // The one owner of whether a mockup is rendered.
            action("render_mockup", "Wants to see how a screen, window or page would look, rendered",
                   .choice, work: false),
            action("walk", "Wants to be walked through an island step by step", .choice, work: false),
            action("whiteboard_walk", "Wants it drawn on the whiteboard and walked step by step", .choice, work: false),
            action("open_code", "Wants code or a file opened in the editor", .choice, work: false),
            action("change_map", "Wants the map of what changed in the code shown or walked", .choice, work: false),
            action("pack_next_layer", "Wants to go one layer deeper on the explanation in view", .choice, work: false),
            action("pack_job", "Wants the job offered on the explanation in view handed to an agent", .choice, work: true),
            action("browser_tab", "Wants a web page opened or used in the browser", .choice, work: false),
            action("source_answer", "Asks about the paper, document or code held on the board, to be answered from it", .choice, work: false),
            action("what_if", "Asks what would happen in the example in view if something were different", .choice, work: false),
            action("answer_on_frame", "Asks about the step of the walk that is paused or just ended", .choice, work: false),
            action("example_answer", "Asks about the worked example drawn on the whiteboard", .choice, work: false),
            action("skill_island", "Wants it explained, or the explanation continued, on the island for this subject", .choice, work: false),
            action("edit_preview", "Wants the web page or app in the preview changed", .choice, work: true),

            // Floors: `draw` visual act cut, `island_answer` island act cut, `answer_feedback` `explanationFeedbackCut`, `report_answer` the choice floor.
            action("draw", "Wants an answer drawn on the whiteboard", .visualAct, work: false),
            action("island_answer", "Wants the answer on a new or existing island", .islandAct, work: false),
            action("report_answer", "Asks about a report on the board", .choice, work: false),
            action("answer_feedback", "Reacts to the explanation in view: likes it, dislikes it, or does not follow it",
                   .explanationFeedback, work: false),
        ]

        static func action(_ key: String, _ label: String, _ floor: RankedAction.Floor, work: Bool) -> RankedAction {
            RankedAction(key: key, label: label, floor: floor, startsWork: work)
        }

        public static var options: [JevAnswers.Option] { all.map { JevAnswers.Option(key: $0.key, label: $0.label) } }

        /// While a loop is live, says only whether the turn is the loop's; the loop's own question
        /// picks the move.
        public static func liveLoopOptions(_ options: [JevAnswers.Option], loop: String) -> [JevAnswers.Option] {
            options.map { option in
                if option.key == "continue_loop" {
                    return JevAnswers.Option(key: option.key, label: "Is about \(loop) or what it has worked out:"
                        + " answers or adds to it, asks to see it, approves, parks or cancels it, or asks to send it"
                        + " to an agent or to implement or build what it describes")
                }
                guard action(option.key)?.startsWork == true else { return option }
                return JevAnswers.Option(key: option.key, label: option.label
                    + ", on a subject other than \(loop)")
            }
        }

        public static func action(_ key: String) -> RankedAction? { all.first { $0.key == key } }

        /// Decided where the loop rules stand (`rankLoops`). Loop opens are new work forms.
        public static let loopKeys: Set<String> = ["continue_loop", "resume_loop", "open_decision"]

        /// Forms of a new run; the routing band picks how it starts.
        public static let newWorkKeys: Set<String> = ["answer_now_go_deeper", "offer_agent",
                                                      "dispatch", "ask_task", "ask_brainstorm_or_one_shot",
                                                      "open_brainstorm", "open_agent_run", "send_earlier_request"]

        /// Forms of words for sent work; the which-task level picks the task.
        public static let toTaskKeys: Set<String> = ["steer", "extend_sent_work", "add_to_named_task"]

        /// Questions count toward the work share but are never taken as the form.
        public static let questionKeys: Set<String> = ["offer_agent", "ask_task", "ask_brainstorm_or_one_shot"]

        /// The work level: every work-starting form, pooled against one bar.
        public static let workKeys: Set<String> = newWorkKeys.union(toTaskKeys)

        /// Picture forms; the place layer picks the place.
        public static let pictureKeys: Set<String> = ["draw", "island_answer"]

        /// Look forms. While a pack is held, `walk` belongs to `pack_layer`.
        public static let lookKeys: Set<String> = ["show", "walk", "open_code", "change_map"]

        /// The show level: every picture and look form, pooled; Bicycle picks the form by share.
        public static let visualKeys: Set<String> = pictureKeys.union(lookKeys)

        /// Each entry's share is its forms' shares added, its floor the lowest eligible floor (work: `workBar`); listed under the largest form (catalogue order on a tie).
        public static let mergedGroups: [(name: String, keys: Set<String>)] = [
            ("work", workKeys), ("show", visualKeys),
        ]

        public static let documentKeys: Set<String> = ["create_document", "focus_document", "edit_document",
                                                       "send_document", "show_brief", "split_brief", "notepad"]

        /// Decided at the work-start place, except a ready change map on the PR pack, taken before
        /// the held offer.
        public static let showKeys: Set<String> = [
            "attach", "show", "render_mockup", "walk", "whiteboard_walk", "open_code", "change_map", "pack_next_layer",
            "pack_job", "browser_tab", "source_answer", "what_if", "answer_on_frame", "example_answer", "skill_island",
            "edit_preview",
        ]

        public static let answerKeys: Set<String> = ["answer_now", acknowledge, "draw", "island_answer", "report_answer",
                                                     "answer_feedback"]

        /// Spoken replies that start nothing and draw nothing.
        public static let plainAnswerKeys: Set<String> = [handBack, acknowledge]

        /// The two picture places, each named by its place, and the spoken answer as a third option.
        public static func choiceOptions(_ first: String, _ second: String) -> [JevAnswers.Option] {
            [first, second, handBack].map { JevAnswers.Option(key: $0, label: placeLabels[$0] ?? $0) }
        }

        static let placeLabels: [String: String] = [
            "draw": "Draw it on the whiteboard",
            "island_answer": "Answer on an island",
            handBack: "Just tell me: a spoken answer with no picture",
        ]

        /// A key as Jev may write it ("one-shot", "Answer now") in the
        /// catalogue's form.
        public static func normalised(_ key: String) -> String {
            key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
        }
    }

    /// The one bar of the work level: the act cut, or the ask cut when the person chose to send when unsure.
    public static func workBar(_ t: Thresholds) -> Double {
        t.unsureBand == .send ? t.workShareAsk : t.workShareAct
    }

    /// The ranker: pure, from `which_action`'s probabilities, the eligible actions and the cut-offs
    /// to an outcome and its trace line.
    public struct WhichActionRanking: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            case unanswered
            case take(String)
            case belowFloor(String)
        }

        public let raw: [String: Double]?
        public let eligible: [String]
        public let rescaled: [(key: String, value: Double)]
        public let floors: [String: Double]
        public let outcome: Outcome
        public struct MergedEntry: Sendable, Equatable {
            public let name: String
            public let listedAs: String
            public let share: Double
            public let floor: Double
            public let forms: [String: Double]
            public let formOrder: [String]
        }

        /// The merged entries of this ranking, one per group with an
        /// eligible form.
        public var merged: [MergedEntry] = []

        public func mergedEntry(_ group: String) -> MergedEntry? { merged.first { $0.name == group } }

        public var workShare: Double? { mergedEntry("work")?.share }

        public func share(_ key: String) -> Double { rescaled.first { $0.key == key }?.value ?? 0 }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.raw == rhs.raw && lhs.eligible == rhs.eligible && lhs.outcome == rhs.outcome
                && lhs.rescaled.map(\.key) == rhs.rescaled.map(\.key) && lhs.rescaled.map(\.value) == rhs.rescaled.map(\.value)
        }

        /// Ranks `eligible` on `probabilities`; the hand-back key is always added.
        public static func rank(_ probabilities: [String: Double]?, eligible proposed: [String], t: Thresholds)
            -> WhichActionRanking {
            let ranked = ActionCatalogue.all
            let rankedKeys = Set(ranked.map(\.key))
            var eligible = [ActionCatalogue.handBack]
            for key in proposed where rankedKeys.contains(key) && !eligible.contains(key) { eligible.append(key) }
            // Catalogue order, so a probability tie falls the same way every time.
            eligible.sort { a, b in
                (ranked.firstIndex { $0.key == a } ?? 0) < (ranked.firstIndex { $0.key == b } ?? 0)
            }
            let floors = Dictionary(uniqueKeysWithValues: eligible.compactMap { key in
                ActionCatalogue.action(key).map { (key, $0.floor.value(t)) }
            })
            guard let probabilities, !probabilities.isEmpty else {
                return WhichActionRanking(raw: nil, eligible: eligible, rescaled: [], floors: floors,
                                          outcome: .unanswered)
            }
            // An option the catalogue no longer holds adds its probability to the hand-back.
            var mass: [String: Double] = [:]
            for (rawKey, value) in probabilities {
                let key = ActionCatalogue.normalised(rawKey)
                let target = rankedKeys.contains(key) ? key : ActionCatalogue.handBack
                mass[target, default: 0] += value
            }
            let kept = eligible.map { (key: $0, value: mass[$0] ?? 0) }
            let total = kept.reduce(0) { $0 + $1.value }
            // Jev put everything on actions no rule proposed: the chain's.
            let rescaled = total > 0 ? kept.map { (key: $0.key, value: $0.value / total) }
                : kept.map { (key: $0.key, value: $0.key == ActionCatalogue.handBack ? 1.0 : 0.0) }
            var merged: [MergedEntry] = []
            var entryFloors = floors
            for group in ActionCatalogue.mergedGroups {
                let forms = rescaled.filter { group.keys.contains($0.key) }
                guard !forms.isEmpty else { continue }
                let share = forms.reduce(0) { $0 + $1.value }
                guard let rep = forms.enumerated().max(by: { a, b in
                    a.element.value == b.element.value ? a.offset > b.offset : a.element.value < b.element.value
                })?.element.key else { continue }
                let floor = group.name == "work" ? Decide.workBar(t) : forms.compactMap { floors[$0.key] }.min() ?? 0
                merged.append(MergedEntry(name: group.name, listedAs: rep, share: share, floor: floor,
                                          forms: Dictionary(uniqueKeysWithValues: forms.map { ($0.key, $0.value) }),
                                          formOrder: forms.map(\.key)))
                entryFloors[rep] = floor
            }
            var entries: [(key: String, value: Double)] = []
            for entry in rescaled {
                if let group = merged.first(where: { $0.forms[entry.key] != nil }) {
                    if entry.key == group.formOrder.first { entries.append((key: group.listedAs, value: group.share)) }
                } else {
                    entries.append(entry)
                }
            }
            let order = entries.enumerated().sorted { a, b in
                a.element.value == b.element.value ? a.offset < b.offset : a.element.value > b.element.value
            }.map(\.element)
            let top = order[0]
            func made(_ outcome: Outcome) -> WhichActionRanking {
                var ranking = WhichActionRanking(raw: probabilities, eligible: eligible, rescaled: rescaled, floors: floors,
                                                 outcome: outcome)
                ranking.merged = merged
                return ranking
            }
            if top.value < entryFloors[top.key] ?? 0 { return made(.belowFloor(top.key)) }
            return made(.take(top.key))
        }

        public func traceLine(group: String) -> String {
            func f(_ value: Double) -> String { String(format: "%.2f", value) }
            let rawPart = raw.map { values in
                values.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    .filter { $0.value >= 0.005 }.map { "\($0.key)=\(f($0.value))" }.joined(separator: ",")
            } ?? "unanswered"
            let rescaledPart = rescaled.isEmpty ? "none"
                : rescaled.map { "\($0.key)=\(f($0.value))" }.joined(separator: ",")
            let floorPart = eligible.map { "\($0)=\(f(floors[$0] ?? 0))" }.joined(separator: ",")
            func named(_ key: String) -> String {
                merged.first { $0.forms[key] != nil }?.name ?? key
            }
            let outcomePart: String
            switch outcome {
            case .unanswered:
                outcomePart = "\(ActionCatalogue.handBack) reason=which_action_unanswered"
            case let .take(key): outcomePart = "take:" + named(key)
            case let .belowFloor(key): outcomePart = "below_floor:\(named(key))"
            }
            let mergedPart = merged.isEmpty ? "none" : merged.map { entry in
                "\(entry.name)=\(f(entry.share))@floor=\(f(entry.floor))["
                    + entry.formOrder.map { "\($0)=\(f(entry.forms[$0] ?? 0))" }.joined(separator: ",") + "]"
            }.joined(separator: ";")
            return "[canvas rank] layer=action group=\(group) which_action=\(rawPart.isEmpty ? "none" : rawPart)"
                + " eligible=\(eligible.joined(separator: ",")) rescaled=\(rescaledPart) floors=\(floorPart)"
                + " merged=\(mergedPart) outcome=\(outcomePart)"
        }

        public static func formPicked(_ line: String, group: String, form: String, by: String) -> String {
            line + " form=\(group):\(form) form_by=\(by)"
        }
    }
}
