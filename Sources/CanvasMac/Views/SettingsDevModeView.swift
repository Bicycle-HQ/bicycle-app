import Base
import KnowledgeBase
import Decide
import Runtime
import SwiftUI

/// Shown only while dev mode is on (⌘⌥/). Tuned values are stored either way and apply only while dev mode is on.
struct DevModeSettingsView: View {
    private var devMode: DevMode { DevMode.shared }

    var body: some View {
        SettingsPageScroll(page: .devMode) {
            SettingsSection(title: "Turn router cut-offs",
                            subtitle: "Each answer the turn router gives is a probability, and these are the "
                                + "lines it is read against. A change applies from the next turn.") {
                HStack {
                    Consequence(devMode.isAllShipped
                                ? "All cut-offs and retrieval settings are at their shipped values."
                                : "Some cut-offs or retrieval settings differ from their shipped values.")
                    Spacer()
                    Button("Reset all to shipped") { devMode.resetAll() }
                        .disabled(devMode.isAllShipped)
                }
            }

            ForEach(Self.groups, id: \.title) { group in
                SettingsSection(title: group.title) {
                    ForEach(group.cuts, id: \.self) { cut in
                        CutRow(cut: cut)
                    }
                }
            }

            // When the loops' questions stop.
            SettingsSection(title: "Question loops",
                            subtitle: "When a brainstorm or an agent run stops asking questions and offers to "
                                + "send the work to a background agent.") {
                LoopCountRow(kind: .enoughAfter)
                CutRow(cut: .loopEnough)
                CutRow(cut: .personAct)
                LoopCountRow(kind: .cap)
            }

            SettingsSection(title: "Answer size") {
                AnswerSizeRow()
            }

            SettingsSection(title: "One reading") {
                OneReadingRow()
            }

            SettingsSection(title: "Explanation way pieces") {
                ExplainWayPiecesRow()
            }

            SettingsSection(title: "Visual by default") {
                CutRow(cut: .visualNeedsImages)
                VisualExplanationNeedRow()
            }

            SettingsSection(title: "Pasted pull request") {
                PasteOpeningWaitRow()
            }

            SettingsSection(title: "Brief before sending") {
                BriefReviewRows()
            }

            SettingsSection(title: "Writing") {
                CaretWaitRow()
            }

            SettingsSection(title: "Rerank") {
                RelevanceFloorRow()
            }

            SettingsSection(title: "Retrieval",
                            subtitle: "How the board is searched for each turn and each recall. A change "
                                + "applies from the next search. Reset all to shipped covers these too.") {
                ForEach(BoardRetrievalKnobs.Knob.allCases, id: \.self) { knob in
                    KnobRow(knob: knob)
                }
            }

            SettingsSection(title: "Notices",
                            subtitle: "How each kind of notice is said when it arrives. Interrupt cuts "
                                + "what is playing; Wait for a pause waits until you and the reply have "
                                + "finished; Show only puts it in Activity and says nothing. Reset all to "
                                + "shipped covers these too.") {
                ForEach(Decide.NoticeKind.allCases, id: \.self) { kind in
                    UrgencyRow(kind: kind)
                }
            }

            SettingsSection(title: "Speech") {
                SettingItem(label: "Speak on the server", anchor: "dev.speakOnServer") {
                    Toggle("Speak on the server", isOn: Binding(
                        get: { devMode.speakOnServer },
                        set: { devMode.setSpeakOnServer($0) }))
                    Consequence("When Bicycle Cloud both answers and speaks, the server writes the reply and "
                                + "speaks it in one step. Off, Bicycle receives the reply and sends it to be "
                                + "spoken, as before. Applies from the next reply.")
                }
            }

            SettingsSection(title: "Bicycle Cloud models") {
                BicycleCloudModelRows()
            }

            SettingsSection(title: "Turn router log") {
                SettingItem(label: "Log turn router calls", anchor: "dev.logRouterCalls") {
                    Toggle("Log turn router calls", isOn: Binding(
                        get: { devMode.logRouterCalls },
                        set: { devMode.setLogRouterCalls($0) }))
                    Consequence("Writes one line to the session log for each turn router call: the questions "
                                + "asked, each answer, the person's words, and the size of everything else it "
                                + "was sent. Works only while dev mode is on.")
                }
            }

            RouterQuestionList()
        }
        // A keyboard-moved value never ends a drag, so write whatever is showing on disappear.
        .onDisappear { devMode.persist() }
    }

    private struct Group {
        let title: String
        let cuts: [JevThresholds.Cut]
    }

    private static let groups: [Group] = [
        // No should-respond cut: nothing reads it.
        Group(title: "Responding", cuts: [.requestIntelligible]),
        Group(title: "Context covers the question", cuts: [.answerInContext]),
        Group(title: "Sending an agent", cuts: [.backgroundWorkOffer, .backgroundWork]),
        Group(title: "Running tasks", cuts: [.continuesRunningTask, .stopsRunningTask, .stopsRunningTaskAsk,
                                             .controlStop]),
        Group(title: "Windows", cuts: [.controlResize, .controlServe]),
        Group(title: "Browser", cuts: [.browserAct, .browserAsk]),
        Group(title: "Brainstorm or one-shot", cuts: [.agentStartsAct, .agentStartsAsk, .brainstormApprove,
                                                         .loopAnswer, .loopSend, .loopWait, .brainstormDecided,
                                                         .brainstormRequestAnswered]),
        Group(title: "Task stated", cuts: [.taskSpecified]),
        Group(title: "Held offers", cuts: [.acceptsPendingOffer, .declinesPendingOffer]),
        Group(title: "After recall", cuts: [.explicitBackgroundAction]),
        Group(title: "Files in play", cuts: [.fileKeepAtLeast, .fileDropBelow]),
        Group(title: "While you speak", cuts: [.needsBoardMemory]),
        Group(title: "Turn program", cuts: [.choiceConfidenceFloor, .collaborateOnBoard, .islandGuess]),
        Group(title: "Walks", cuts: [.wantsWalk, .walkSubject, .subjectOnBoard, .frameAnswerSee]),
        Group(title: "Writing documents", cuts: [.editPartConfidence]),
        Group(title: "Island author", cuts: [.authorPassage]),
        Group(title: "Explanation way", cuts: [.explainWayGate, .explainWayCost, .explainWayPlace, .explainWayFallback, .namedPicture, .learnWhiteboard,
                                                  .packFollowUp, .codeMapFirst]),
        Group(title: "Ask to draw", cuts: [.askDrawHigh, .askDrawLow]),
        Group(title: "Ask when unsure", cuts: [.placeTieMargin, .placeTieCeiling, .islandTieMargin, .followUpFloor,
                                               .sameAnswer]),
        Group(title: "Drawing speech", cuts: [.drawingSpeechReply]),
        Group(title: "Tasks", cuts: [.whichTask, .changesProject, .whichActionMargin, .workShareAsk, .workShareAct,
                                     .mockupFidelity]),
        // Related answers combined by noisy-OR, read only on turns no other rule acted on.
        Group(title: "Combined scores", cuts: [.visualAct, .visualAsk, .islandAct, .islandAsk, .aboutProjectAct,
                                               .aboutProjectAsk, .walkIslandAct, .walkIslandAsk, .runningTaskAct,
                                               .runningTaskAsk]),
    ]
}

private struct CutRow: View {
    let cut: JevThresholds.Cut
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.thresholds[cut] }
    private var shipped: Double { JevThresholds.shipped[cut] }

    var body: some View {
        SettingItem(label: cut.label, anchor: "dev." + cut.rawValue) {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value },
                                      set: { devMode.set(cut, to: $0, persist: false) }),
                       in: 0...1, step: 0.01,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { devMode.set(cut, to: shipped) }
                    .disabled(value == shipped)
            }
            Consequence(cut.sentence)
        }
    }
}

/// Counts are whole answered questions.
private struct LoopCountRow: View {
    enum Kind { case enoughAfter, cap }
    let kind: Kind
    private var devMode: DevMode { DevMode.shared }

    private var value: Double {
        kind == .cap ? devMode.thresholds.loopQuestionCap : devMode.thresholds.loopEnoughAfter
    }
    private var shipped: Double {
        kind == .cap ? JevThresholds.shipped.loopQuestionCap : JevThresholds.shipped.loopEnoughAfter
    }

    private func set(_ value: Double, persist: Bool) {
        if kind == .cap { devMode.setLoopQuestionCap(value, persist: persist) }
        else { devMode.setLoopEnoughAfter(value, persist: persist) }
    }

    var body: some View {
        SettingItem(label: kind == .cap ? "Most questions" : "Questions before asking if there is enough",
                    anchor: kind == .cap ? "dev.loopQuestionCap" : "dev.loopEnoughAfter") {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value }, set: { set($0, persist: false) }),
                       in: kind == .cap ? JevThresholds.loopQuestionCapRange : JevThresholds.loopEnoughAfterRange,
                       step: 1,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { set(shipped, persist: true) }
                    .disabled(value == shipped)
            }
            Consequence(kind == .cap
                        ? "At this many answered questions, a brainstorm or agent run asks no more and offers to "
                            + "send the work, whatever the turn router says. Asking for a stress test lifts it. "
                            + "Applies to loops that open after the change."
                        : "Until this many questions are answered, Bicycle does not ask the turn router whether "
                            + "there is enough to start. From then on it asks after every answer. Applies to loops "
                            + "that open after the change.")
        }
    }
}

private struct AnswerSizeRow: View {
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.thresholds.answerSizeIslandFrom }
    private var shipped: Double { JevThresholds.shipped.answerSizeIslandFrom }

    var body: some View {
        SettingItem(label: "Island from answer size", anchor: "dev.answerSizeIslandFrom") {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value },
                                      set: { devMode.setAnswerSizeIslandFrom($0, persist: false) }),
                       in: JevThresholds.answerSizeRange, step: 0.1,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { devMode.setAnswerSizeIslandFrom(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("The turn router rates how big a good answer is, from 1 (one line) to 5 (a long "
                        + "reference). At or above this, the parts go to an island and the voice gives the "
                        + "gist; below it, the answer is spoken only.")
        }
    }
}

private struct OneReadingRow: View {
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.thresholds.oneReadingAskBelow }
    private var shipped: Double { JevThresholds.shipped.oneReadingAskBelow }

    var body: some View {
        SettingItem(label: "Ask below this reading", anchor: "dev.oneReadingAskBelow") {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value },
                                      set: { devMode.setOneReadingAskBelow($0, persist: false) }),
                       in: JevThresholds.oneReadingRange, step: 0.1,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { devMode.setOneReadingAskBelow(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("The turn router rates how clearly the request can be read, from 0 (cannot tell) to 3 "
                        + "(one clear reading). Below this, Bicycle asks: below 0.5 to say it again, otherwise "
                        + "which reading is meant.")
        }
    }
}

private struct VisualExplanationNeedRow: View {
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.thresholds.visualExplanationNeed }
    private var shipped: Double { JevThresholds.shipped.visualExplanationNeed }

    var body: some View {
        SettingItem(label: "Island for explaining", anchor: "dev.visualExplanationNeed") {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value },
                                      set: { devMode.setVisualExplanationNeed($0, persist: false) }),
                       in: JevThresholds.explanationNeedRange, step: 0.1,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { devMode.setVisualExplanationNeed(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("The turn router rates how much explaining the answer needs, from 0 to 4. At or above "
                        + "this, a question that the context answers gets an island beside the voice. One fact, "
                        + "small talk and control turns stay spoken.")
        }
    }
}

private struct PasteOpeningWaitRow: View {
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.thresholds.pasteOpeningWaitSeconds }
    private var shipped: Double { JevThresholds.shipped.pasteOpeningWaitSeconds }

    var body: some View {
        SettingItem(label: "Wait before the offer (seconds)", anchor: "dev.pasteOpeningWaitSeconds") {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value },
                                      set: { devMode.setPasteOpeningWaitSeconds($0, persist: false) }),
                       in: JevThresholds.pasteOpeningWaitRange, step: 0.5,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { devMode.setPasteOpeningWaitSeconds(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("After you paste a pull request with the mic on, or turn the mic on with one pasted, "
                        + "Bicycle waits this long for you to speak first. If you say nothing, it offers to dive "
                        + "into the pull request.")
        }
    }
}

private struct ExplainWayPiecesRow: View {
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.thresholds.explainWayMaxPieces }
    private var shipped: Double { JevThresholds.shipped.explainWayMaxPieces }

    var body: some View {
        SettingItem(label: "Most pieces", anchor: "dev.explainWayMaxPieces") {
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { value },
                                      set: { devMode.setExplainWayMaxPieces($0, persist: false) }),
                       in: JevThresholds.explainWayPiecesRange, step: 1,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                ThresholdFigure(value: value, shipped: shipped)
                Button("Reset") { devMode.setExplainWayMaxPieces(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("A process explanation gets at most this many pieces: the main walk, then the code "
                        + "and comparison supports that pass the cost line.")
        }
    }
}

private struct BriefReviewRows: View {
    private var devMode: DevMode { DevMode.shared }
    private var value: BriefReviewPolicy { devMode.thresholds.briefReview }
    private var shipped: BriefReviewPolicy { JevThresholds.shipped.briefReview }

    var body: some View {
        CutRow(cut: .requestFinished)
        CutRow(cut: .detailedBrief)
        SettingItem(label: "Wait for the rest of a request", anchor: "dev.briefWaitSeconds") {
            HStack(spacing: Space.md) {
                Stepper(String(format: "%.1f s", value.waitSeconds),
                        value: Binding(get: { value.waitSeconds }, set: { devMode.setBriefWaitSeconds($0) }),
                        in: BriefReviewPolicy.waitRange, step: 0.5)
                Button("Reset") { devMode.setBriefWaitSeconds(shipped.waitSeconds) }
                    .disabled(value.waitSeconds == shipped.waitSeconds)
            }
            Consequence("When the turn router reads a spoken request as unfinished, Bicycle stays silent this long "
                        + "for more speech, then answers what was said. More speech joins the request. Shipped: "
                        + String(format: "%.1f s", shipped.waitSeconds) + ".")
        }
    }
}

private struct CaretWaitRow: View {
    private var devMode: DevMode { DevMode.shared }
    private var value: Double { devMode.thresholds.caretWaitSeconds }
    private var shipped: Double { JevThresholds.shipped.caretWaitSeconds }

    var body: some View {
        SettingItem(label: "Wait while writing", anchor: "dev.caretWaitSeconds") {
            HStack(spacing: Space.md) {
                Stepper(String(format: "%.1f s", value),
                        value: Binding(get: { value }, set: { devMode.setCaretWaitSeconds($0) }),
                        in: JevThresholds.caretWaitRange, step: 0.1)
                Button("Reset") { devMode.setCaretWaitSeconds(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("While a document is open for writing, Bicycle waits this long for the turn router before "
                        + "it asks whether to add or change. Shipped: " + String(format: "%.1f s", shipped) + ".")
        }
    }
}

private struct RelevanceFloorRow: View {
    private var devMode: DevMode { DevMode.shared }
    private static let firstFloor = 0.3

    private var floor: Double? { devMode.thresholds.relevanceFloor }

    var body: some View {
        SettingItem(label: "Relevance floor", anchor: "dev.relevanceFloor") {
            Toggle("No floor", isOn: Binding(
                get: { floor == nil },
                set: { devMode.setRelevanceFloor($0 ? nil : Self.firstFloor) }))
            HStack(spacing: Space.md) {
                Slider(value: Binding(get: { floor ?? Self.firstFloor },
                                      set: { devMode.setRelevanceFloor($0, persist: false) }),
                       in: 0...1, step: 0.01,
                       onEditingChanged: { editing in if !editing { devMode.persist() } })
                    .disabled(floor == nil)
                Text(floor.map { String(format: "%.2f", $0) } ?? "none")
                    .font(Typography.body)
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
                Text("shipped: no floor")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                Button("Reset") { devMode.setRelevanceFloor(nil) }
                    .disabled(floor == nil)
            }
            Consequence("When reranking is on, search results scored below this are left out of the "
                        + "answer. With no floor, every result is kept. While dev mode is on this replaces "
                        + "the floor stored with the Knowledge base settings.")
        }
    }
}

private struct KnobRow: View {
    let knob: BoardRetrievalKnobs.Knob
    private var devMode: DevMode { DevMode.shared }

    private var value: Double { devMode.retrieval[knob] }
    private var shipped: Double { BoardRetrievalKnobs.shipped[knob] }

    var body: some View {
        SettingItem(label: knob.label, anchor: "dev.retrieval." + knob.rawValue) {
            HStack(spacing: Space.md) {
                if knob.isWhole {
                    Stepper(value: Binding(get: { Int(value) }, set: { devMode.set(knob, to: Double($0)) }),
                            in: knob.range(in: devMode.retrieval)) {
                        Text(Self.figure(value, whole: true))
                            .font(Typography.body)
                            .monospacedDigit()
                    }
                    .fixedSize()
                } else {
                    Slider(value: Binding(get: { value }, set: { devMode.set(knob, to: $0, persist: false) }),
                           in: BoardRetrievalKnobs.similarityRange, step: 0.01,
                           onEditingChanged: { editing in if !editing { devMode.persist() } })
                    Text(Self.figure(value, whole: false))
                        .font(Typography.body)
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                Text("shipped " + Self.figure(shipped, whole: knob.isWhole))
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if knob.isWhole { Spacer() }
                Button("Reset") { devMode.set(knob, to: shipped) }
                    .disabled(value == shipped)
            }
            Consequence(knob.sentence)
        }
    }

    static func figure(_ value: Double, whole: Bool) -> String {
        whole ? String(Int(value)) : String(format: "%.2f", value)
    }
}

extension BoardRetrievalKnobs.Knob {
    /// Passage counts stay at or under the rerank pool and the larger candidate count.
    func range(in knobs: BoardRetrievalKnobs) -> ClosedRange<Int> {
        switch self {
        case .maxPassages, .recallPassages: BoardRetrievalKnobs.passageRange.lowerBound...knobs.passageCeiling
        case .rrfK: Int(BoardRetrievalKnobs.rrfKRange.lowerBound)...Int(BoardRetrievalKnobs.rrfKRange.upperBound)
        default: BoardRetrievalKnobs.limitRange
        }
    }

    var label: String {
        switch self {
        case .lexicalLimit: "Keyword candidates"
        case .semanticLimit: "Meaning candidates"
        case .minimumSimilarity: "Meaning match floor"
        case .rrfK: "Fusion constant"
        case .rerankPool: "Rerank pool"
        case .maxPassages: "Passages per turn"
        case .recallPassages: "Passages per recall"
        }
    }

    var sentence: String {
        switch self {
        case .lexicalLimit:
            "How many passages keyword search offers for each search."
        case .semanticLimit:
            "How many passages the search by meaning offers for each search."
        case .minimumSimilarity:
            "A passage found by meaning is offered only when it is at least this similar to what was said."
        case .rrfK:
            "When the two searches' rankings are merged, a higher value gives a top-ranked passage less of a "
                + "lead over the ones below it."
        case .rerankPool:
            "How many merged passages go on to reranking and the final cut."
        case .maxPassages:
            "How many passages go into each turn's context. At most the rerank pool and the larger candidate "
                + "count."
        case .recallPassages:
            "How many passages a recall returns to the voice model. At most the rerank pool and the larger "
                + "candidate count."
        }
    }
}

private struct RouterQuestionList: View {
    private var devMode: DevMode { DevMode.shared }
    private static let entries = TurnRouterQuestions.catalog
    private static let calls = ["Turn", "Files", "Rerank", "Presentation"]

    var body: some View {
        SettingsSection(title: "What the turn router is asked",
                        subtitle: "Each question exactly as it is sent, grouped by the call that asks it. "
                            + "Read only.") {
            ForEach(Self.calls, id: \.self) { call in
                Text(call + " call")
                    .font(Typography.title)
                    .padding(.top, Space.md)
                ForEach(Self.entries.filter { $0.call == call }) { entry in
                    QuestionEntry(entry: entry, thresholds: devMode.thresholds)
                }
            }
        }
    }
}

private struct QuestionEntry: View {
    let entry: TurnRouterQuestions.Entry
    let thresholds: JevThresholds

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.sm) {
                Text(entry.key).font(Typography.code)
                Text(entry.type)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
            Consequence(entry.when)
            Text(entry.instructions)
                .font(Typography.body)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(entry.criteria, id: \.answer) { criterion in
                HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                    Text(criterion.answer).font(Typography.code)
                    Text(criterion.meaning)
                        .font(Typography.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(entry.cuts, id: \.self) { cut in
                Text("Read against \(cut.label): " + String(format: "%.2f", thresholds[cut])
                     + String(format: " (shipped %.2f)", JevThresholds.shipped[cut]))
                    .font(Typography.label)
                    .monospacedDigit()
            }
            if entry.readsRelevanceFloor {
                Text("Read against Relevance floor: "
                     + (thresholds.relevanceFloor.map { String(format: "%.2f", $0) } ?? "none")
                     + " (shipped: no floor)")
                    .font(Typography.label)
                    .monospacedDigit()
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, Space.xs)
    }
}

private struct UrgencyRow: View {
    let kind: Decide.NoticeKind
    private var devMode: DevMode { DevMode.shared }

    private var value: Urgency { devMode.eventUrgencies.urgency(for: kind) }
    private var shipped: Urgency { Decide.EventUrgencyDefaults.shipped.urgency(for: kind) }

    var body: some View {
        SettingItem(label: kind.label, anchor: "dev.notice." + kind.rawValue) {
            HStack(spacing: Space.md) {
                Picker(kind.label, selection: Binding(get: { value },
                                                      set: { devMode.setUrgency($0, for: kind) })) {
                    ForEach(Urgency.allCases, id: \.self) { urgency in
                        Text(urgency.label).tag(urgency)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Text("shipped: " + shipped.label)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { devMode.setUrgency(shipped, for: kind) }
                    .disabled(value == shipped)
            }
        }
    }
}

extension Decide.NoticeKind {
    var label: String {
        switch self {
        case .agentFinished: "Agent finished"
        case .agentFailed: "Agent failed"
        case .consent: "Consent question"
        case .edit: "Whiteboard edit"
        case .alert: "Alert"
        }
    }
}

extension Urgency {
    var label: String {
        switch self {
        case .interrupt: "Interrupt"
        case .waitForPause: "Wait for a pause"
        case .showOnly: "Show only"
        }
    }
}

private struct BicycleCloudModelRows: View {
    private var devMode: DevMode { DevMode.shared }
    private var models: BicycleCloudModels { devMode.cloudModels }
    private static let shipped = BicycleCloudModels.shipped

    var body: some View {
        effortRow(label: "Island author reasoning", anchor: "dev.bicycleCloudAuthorEffort",
                  value: models.authorEffort, shipped: Self.shipped.authorEffort) { effort in
            var next = models; next.authorEffort = effort; devMode.setCloudModels(next)
        }
        effortRow(label: "Whiteboard example reasoning", anchor: "dev.bicycleCloudExampleWriterEffort",
                  value: models.exampleWriterEffort, shipped: Self.shipped.exampleWriterEffort) { effort in
            var next = models; next.exampleWriterEffort = effort; devMode.setCloudModels(next)
        }
    }

    private func effortRow(label: String, anchor: String, value: BicycleCloudModels.Effort?,
                           shipped: BicycleCloudModels.Effort?,
                           set: @escaping (BicycleCloudModels.Effort?) -> Void) -> some View {
        SettingItem(label: label, anchor: anchor) {
            HStack(spacing: Space.md) {
                // "Server default" sends no reasoning_effort, so Bicycle Cloud's own setting decides.
                Picker(label, selection: Binding(get: { value }, set: set)) {
                    ForEach(BicycleCloudModels.effortChoices, id: \.self) { effort in
                        Text(BicycleCloudModels.displayName(effort)).tag(effort)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Text("shipped: " + BicycleCloudModels.displayName(shipped))
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { set(shipped) }
                    .disabled(value == shipped)
            }
            Consequence("How hard Bicycle Cloud thinks on this job. "
                        + "Server default sends no level, so Bicycle Cloud's own setting decides.")
        }
    }
}

private struct ThresholdFigure: View {
    let value: Double
    let shipped: Double

    var body: some View {
        HStack(spacing: Space.sm) {
            Text(String(format: "%.2f", value))
                .font(Typography.body)
                .monospacedDigit()
                .frame(width: 44, alignment: .trailing)
            Text(String(format: "shipped %.2f", shipped))
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

extension JevThresholds.Cut {
    var label: String {
        switch self {
        case .shouldRespond: "Answer a backchannel"
        case .requestIntelligible: "Request understood"
        case .backgroundWorkOffer: "Offer an agent"
        case .backgroundWork: "Send an agent"
        case .continuesRunningTask: "Replace the running task"
        case .stopsRunningTask: "Stop the running task"
        case .stopsRunningTaskAsk: "Ask whether to stop the running task"
        case .browserAct: "Open a browser tab"
        case .browserAsk: "Ask whether to open a browser tab"
        case .agentStartsAct: "One-shot the work"
        case .agentStartsAsk: "Ask whether to brainstorm or one-shot"
        case .brainstormApprove: "Approve the design doc"
        case .loopAnswer: "A reply is the answer to the asked question"
        case .loopSend: "Send the brief now"
        case .loopWait: "Wait when you say stop or wait"
        case .loopEnough: "Enough to start"
        case .personAct: "You asked Bicycle to act"
        case .brainstormDecided: "A new question is already decided"
        case .brainstormRequestAnswered: "The request already answers a question"
        case .controlStop: "A sure stop ends the running task"
        case .controlResize: "Maximize or restore a window"
        case .controlServe: "Start, restart or stop a preview's server"
        case .taskSpecified: "Task stated"
        case .acceptsPendingOffer: "Accept a held offer"
        case .declinesPendingOffer: "Decline a held offer"
        case .explicitBackgroundAction: "Explicit request after recall"
        case .fileKeepAtLeast: "Keep a file"
        case .fileDropBelow: "Drop a file"
        case .needsBoardMemory: "Search the board early"
        case .collaborateOnBoard: "Sketch together"
        case .choiceConfidenceFloor: "Choice confidence floor"
        case .wantsWalk: "Asks for a walk"
        case .walkSubject: "Walk subject"
        case .subjectOnBoard: "Subject is an island's main subject"
        case .islandGuess: "Answer goes on a guessed island"
        case .authorPassage: "Passage goes to the island's author"
        case .editPartConfidence: "Part of the document an edit goes to"
        case .requestFinished: "Request finished"
        case .detailedBrief: "Detailed brief"
        case .answerInContext: "Context states the answer"
        case .explainWayCost: "Support way cost line"
        case .explainWayPlace: "Walk goes on the whiteboard"
        case .explainWayFallback: "Figure when there is no process"
        case .namedPicture: "Kind of picture the person named"
        case .learnWhiteboard: "Learn example goes on the whiteboard"
        case .packFollowUp: "Follow-up stays in the pack"
        case .codeMapFirst: "Code map comes first"
        case .askDrawHigh: "Ask to draw: draw"
        case .askDrawLow: "Ask to draw: ask"
        case .explainWayGate: "Explain as a process"
        case .drawingSpeechReply: "Reply while you draw"
        case .frameAnswerSee: "Label the paused step"
        case .whichTask: "Task pick marked low"
        case .changesProject: "Agent may change files"
        case .whichActionMargin: "Action margin"
        case .workShareAsk: "Work: ask"
        case .workShareAct: "Work: start"
        case .placeTieMargin: "Place tie: margin"
        case .placeTieCeiling: "Place tie: ceiling"
        case .islandTieMargin: "Island tie: margin"
        case .followUpFloor: "Follow-up: add to its island"
        case .sameAnswer: "Answer already on an island"
        case .mockupFidelity: "Mockup: render the real screen"
        case .visualAct: "Visual: draw"
        case .visualAsk: "Visual: ask to draw"
        case .islandAct: "Island or spoken: island"
        case .islandAsk: "Island or spoken: spoken"
        case .aboutProjectAct: "About this project: treat as about it"
        case .aboutProjectAsk: "About this project: ask to look it up"
        case .walkIslandAct: "Walk an island: walk it"
        case .walkIslandAsk: "Walk an island: ask"
        case .runningTaskAct: "Running task: add to it"
        case .runningTaskAsk: "Running task: ask"
        case .visualNeedsImages: "Island for pictures"
        }
    }

    var sentence: String {
        switch self {
        case .shouldRespond:
            "A turn heard as a backchannel or noise is answered only when the chance it wants a reply is at "
                + "or above this."
        case .requestIntelligible:
            "Below this, the request counts as not understood."
        case .backgroundWorkOffer:
            "From this up to the send cut-off, Bicycle asks whether to send an agent. Must stay below Send "
                + "an agent."
        case .backgroundWork:
            "At or above this, the turn is sent to a background agent. Must stay above Offer an agent."
        case .continuesRunningTask:
            "At or above this, a refinement cancels the running task and sends the merged request in its "
                + "place."
        case .stopsRunningTask:
            "At or above this, a request to stop or move the running task is carried out. Stop and cancel "
                + "count as one action: their chances are added. When no task is named, Bicycle asks which. "
                + "Must stay above Ask whether to stop the running task."
        case .stopsRunningTaskAsk:
            "From this up to Stop the running task, Bicycle asks whether to stop the running task, or which "
                + "one when several run. Below it, the turn is answered."
        case .browserAct:
            "The browser score is the lowest of three answers: the person wants a website, its address can be known from the words, and a browser tab is the better "
                + "way to do it. At or above this, Bicycle opens a browser tab at once. Must stay above Ask "
                + "whether to open a browser tab."
        case .browserAsk:
            "From this up to Open a browser tab, when a browser tab is the likelier way, Bicycle asks whether to "
                + "open the request in a browser tab. Below it, the turn is read as usual and may go to an agent."
        case .agentStartsAct:
            "The chance that an agent could start the work now, with no decision only you can make. At or above "
                + "this, Bicycle prepares the work for an agent at once. With no answer, it does the same. Must "
                + "stay above Ask whether to brainstorm or one-shot."
        case .agentStartsAsk:
            "From this up to One-shot the work, Bicycle asks whether to brainstorm the work on the board or "
                + "one-shot it. Below it, Bicycle starts a brainstorm."
        case .brainstormApprove:
            "At or above this, a reply heard as an explicit approval approves the design doc, and only when "
                + "Bicycle asked for approval. Below it, Bicycle asks again."
        case .loopAnswer:
            "While a brainstorm or agent run asks a question, a reply heard as an answer to it at or above this "
                + "(and at least as likely as other work) is kept as the person's own answer."
        case .loopSend:
            "While a brainstorm or agent run asks questions, a reply heard as \"send it now\" at or above this sends "
                + "the brief at once, with Bicycle's picks for the questions still open. Below it, nothing is sent. "
                + "The Send the brief button sends with no cut."
        case .personAct:
            "The turn router rates every turn: did you ask Bicycle to act, ask a question, give information or "
                + "answer one? At or above this chance of \"act\", a brainstorm, agent run or decision may send, pick "
                + "or hand off. Below it, nothing starts: Bicycle says what is open and offers to do it. A press on "
                + "the step's own button acts with no cut."
        case .loopEnough:
            "Once enough questions are answered, the turn router rates after each answer whether a builder could "
                + "start the work now without asking anything else. Above this chance, Bicycle stops asking and "
                + "offers to send the work to a background agent. At or below it, Bicycle asks the next question."
        case .brainstormDecided:
            "When a brainstorm adds a question after your answers, the turn router rates whether your answers, the "
                + "approach you picked or your words already decide it. At or above this chance, Bicycle does not ask "
                + "it: the detail goes to Left to the builder with the recommended choice. Below it, Bicycle asks it."
        case .brainstormRequestAnswered:
            "When a brainstorm writes a question, the turn router rates whether your request already answers it. "
                + "At or above this chance, Bicycle does not ask it: the detail goes to Left to the builder with the "
                + "recommended choice. Below it, Bicycle asks it."
        case .loopWait:
            "While a brainstorm or agent run asks questions, a reply heard as \"stop or wait for now\" at or above "
                + "this keeps the answer and stops asking until you speak or click again."
        case .controlStop:
            "At or above this, a turn heard as stop ends the running task, whatever else the turn router "
                + "made of the turn. Below it, the turn is read as usual."
        case .controlResize:
            "At or above this, a turn heard as maximize or restore fills the board with a window or brings "
                + "the board back, whatever else the turn router made of the turn. It never goes to a task."
        case .controlServe:
            "At or above this, a turn heard as start, restart or stop the server acts on a preview island's "
                + "server, whatever else the turn router made of the turn. It never goes to a task."
        case .taskSpecified:
            "Below this, Bicycle asks what the agent should do before sending one."
        case .acceptsPendingOffer:
            "At or above this, a reply to Bicycle's offer counts as yes and the agent is sent. Must stay "
                + "above Decline a held offer."
        case .declinesPendingOffer:
            "At or below this, the reply counts as no and the offer is dropped. Between the two, the offer "
                + "stays held."
        case .explicitBackgroundAction:
            "After a search of the board, at or above this the turn counts as an explicit request for "
                + "background work."
        case .fileKeepAtLeast:
            "At or above this, a file stays in play. Must stay above Drop a file."
        case .fileDropBelow:
            "Below this, a file leaves at once. Between the two, a second unsure answer in a row drops it."
        case .needsBoardMemory:
            "While you speak, an answer at or above this that the question needs the board's documents or "
                + "memory starts searching them for the rest of the turn. Used only while Decide while you "
                + "speak is on."
        case .collaborateOnBoard:
            "At or above this, an answer with no place named goes on the whiteboard as a sketch started "
                + "together."
        case .choiceConfidenceFloor:
            "A turn kind or named place chosen with less confidence than this is ignored: the turn is "
                + "answered, and no place counts as named."
        case .wantsWalk:
            "At or above this, the person asks to be shown it worked through: step by step, or with an "
                + "example or numbers. Below it, no "
                + "island is walked, whatever the answer's shape."
        case .walkSubject:
            "At or above this, the turn router's pick of the island to walk counts. Below it, the topic is "
                + "explained fresh."
        case .subjectOnBoard:
            "At or above this, an island has the thing to walk through as its main subject, so it is walked. "
                + "Below it, the topic is explained fresh."
        case .islandGuess:
            "When the place for an answer is below the choice floor but is an island already on the board, "
                + "chosen at or above this and above no place, the answer goes on that island instead of a "
                + "new one."
        case .authorPassage:
            "At or above this, a knowledge-base passage the voice received counts as needed to answer the "
                + "question and is given to the island's author. Passages the voice found with recall are "
                + "always given."
        case .editPartConfidence:
            "At or above this, a voice edit goes into the part of the document the turn router picked. "
                + "Below it, Bicycle asks which of the two likeliest parts is meant."
        case .requestFinished:
            "Below this, a spoken request reads as unfinished and Bicycle waits silently for the rest before it "
                + "answers or acts."
        case .detailedBrief:
            "At or above this, the person is building a big, detailed prompt for an agent, so the brief "
                + "opens for review before it is sent. Below it, a quick, self-contained request is sent at once."
        case .answerInContext:
            "On a question about this project that the context covers partly or completely, below this the "
                + "context only talks about the same topic: the voice says what the context supports, says it "
                + "is checking, and a lookup agent is sent with the question. At or above it, the voice answers."
        case .explainWayCost:
            "On a process explanation, a code or comparison piece is added beside the walk when its score is "
                + "at or above this."
        case .explainWayGate:
            "When the best way to explain the answer (a state walk, a flowchart, a sequence, a pipeline, a cause "
                + "chain or a timeline) scores at or above this, the answer is explained step by step, even when "
                + "the turn router did not call it a process."
        case .explainWayFallback:
            "When the example writer finds no process to walk, the island shows the best-ranked figure that is "
                + "read as a whole (a timeline, a schema, plan beside built, a chart) when its score is at or above "
                + "this. Below it, the island is a plain answer."
        case .namedPicture:
            "When the person names a kind of picture (a timeline, a flowchart, a sequence diagram, a swimlane, a "
                + "state machine, a chart, a data flow diagram, a database schema or a pipeline) and the chance that they named it is at or above this, the picture is "
                + "that kind. Below it, the best-scored way is the kind."
        case .explainWayPlace:
            "On a process explanation, when changing the drawing would teach the person something at or above "
                + "this, the walk goes on the whiteboard. Below it, the walk goes on an island."
        case .packFollowUp:
            "While the board holds a subject a skill pack teaches (an idea, a paper), a follow-up such as "
                + "\"show me the code\" or \"go deeper\" stays in that pack when the chance it keeps the pack and the "
                + "chance it names one of the pack's ways in are both at or above this. Below it, the turn is routed "
                + "as usual."
        case .codeMapFirst:
            "On a pull request, when the code map is ready and not yet shown, and the chance that you are asking "
                + "about that map is at or above this, the map is shown before any held offer or pack follow-up "
                + "answers the turn. Below it, the turn is routed as usual."
        case .askDrawHigh:
            "On a follow-up that asks to understand an idea, with no walk, place or format asked for, when the "
                + "chance that the idea runs step by step over a structure (a graph, a tree, an array) is at or above "
                + "this, Bicycle walks it on the whiteboard. Provisional: to be set from a 30-turn eval. Must stay "
                + "above Ask to draw: ask."
        case .askDrawLow:
            "The same turn, with the chance from this up to Ask to draw: draw: the voice answers in one or two "
                + "sentences, then asks whether to show it on the whiteboard. Below this, the answer is voice only. "
                + "Provisional: to be set from a 30-turn eval."
        case .learnWhiteboard:
            "When you ask to learn an idea, and the chance that it runs step by step over a data structure "
                + "(a graph, a tree, a list or an array) is at or above this, the example and its walk go on the "
                + "whiteboard. Below it, they go on the Learn island."
        case .frameAnswerSee:
            "While a walk is paused, a question is answered on the same picture. When the chance that you want "
                + "to see the thing itself is at or above this, the answer also writes a short label beside the "
                + "paused step, such as a formula. The label goes when the walk goes on. Provisional."
        case .drawingSpeechReply:
            "While you draw on the whiteboard, your words get a reply now when the chance they ask Bicycle a "
                + "question, ask its opinion or tell it to act is at or above this. Below it, they are kept as "
                + "context for the reply after you stop drawing."
        case .whichActionMargin:
            "Bicycle reads which action you want (answer, send an agent, add to a task, and so on), drops the "
                + "actions that cannot apply, and rescales the rest. The top action is taken only when it leads "
                + "the next by at least this. Closer than this, a setting may break the tie, else Bicycle asks "
                + "you to choose."
        case .workShareAsk:
            "Bicycle adds up the chance that you want an agent to work on this (send one, prepare a run, "
                + "answer and check with an agent, and so on). Below this it answers and starts no work; from "
                + "this up to the start cut it asks you first. Chosen by hand."
        case .workShareAct:
            "When the chance that you want an agent to work on this is at or above this, Bicycle starts the "
                + "work. Between the ask cut and this, it asks you first. Chosen by hand."
        case .placeTieMargin:
            "When the whiteboard and an island are the two most likely places for the answer, and their "
                + "chances are closer than this, Bicycle asks where to put it."
        case .placeTieCeiling:
            "Bicycle asks where to put the answer only when the most likely place's chance is below this."
        case .followUpFloor:
            "When the chance that your question follows up on what one island or drawing holds is at or "
                + "above this, the answer is added there as a new section."
        case .sameAnswer:
            "When the chance that an island already on the board answers your question is at or above this, "
                + "Bicycle shows you that island and answers from it instead of writing a new one. Provisional."
        case .islandTieMargin:
            "When two islands could hold the answer (or one island and a new one), and their chances are "
                + "closer than this, Bicycle asks which island you mean."
        case .mockupFidelity:
            "When you ask to see how a screen would look, and the chance that you asked to render the real "
                + "screen is at or above this, Bicycle reads the screen's code and draws it as it is now and with "
                + "the change. Below it, Bicycle draws the steps: what you do, what you enter and what appears."
        case .changesProject:
            "When the chance that you asked to change files in the project is at or above this, the agent may "
                + "write. Below it, the agent only reads. A request Jev did not answer keeps the agent's settings."
        case .whichTask:
            "Each instruction goes where its most likely choice points: a task joins it, new work opens a "
                + "task, and none joins no task. A top task below this still joins; the log marks it low."
        case .visualAct:
            "On a turn nothing else acted on, the chances that the whiteboard was named, a diagram was named "
                + "and the person wants to sketch together are combined. At or above this, Bicycle draws. Must "
                + "stay above Visual: ask to draw."
        case .visualAsk:
            "From this up to Visual: draw, Bicycle asks whether to draw it on the whiteboard. Below it, the "
                + "answer is only spoken."
        case .islandAct:
            "On a turn nothing else acted on, the chance that an island was named and the answer's size are "
                + "combined. At or above this, the answer goes on a new island. Must stay above Island or "
                + "spoken: spoken."
        case .islandAsk:
            "From this up to Island or spoken: island, the answer is spoken and the log notes it nearly went "
                + "on an island. Bicycle does not ask."
        case .aboutProjectAct:
            "On a turn nothing else acted on, the chances that the question needs the board's memory and that "
                + "its subject is on the board are combined. At or above this, it counts as a question about "
                + "this project, and a lookup agent is sent when the context falls short. Must stay above "
                + "About this project: ask to look it up."
        case .aboutProjectAsk:
            "From this up to About this project: treat as about it, when the context falls short Bicycle asks "
                + "whether to look it up in the project. Below it, the voice answers from what it has."
        case .walkIslandAct:
            "When a walk is asked for and no island was found for it, the chances that the walk names an island "
                + "and that the island has this subject are combined. At or above this, that island is walked. "
                + "Must stay above Walk an island: ask."
        case .walkIslandAsk:
            "From this up to Walk an island: walk it, Bicycle asks whether to walk that island or explain it "
                + "fresh. Below it, the topic is explained fresh."
        case .runningTaskAct:
            "When new work would start a new agent while an agent runs, the chances that the words belong to "
                + "that agent's task and refine it are combined. At or above this, the words go to that agent. "
                + "Must stay above Running task: ask."
        case .runningTaskAsk:
            "From this up to Running task: add to it, Bicycle asks whether to add the words to the running agent "
                + "or start a new one. Below it, a new agent starts."
        case .visualNeedsImages:
            "On a question that the context answers, when the turn router rates the need to see the things at "
                + "or above this, the answer gets an island beside the voice. Below it, and below the explanation "
                + "need too, the voice can answer alone."
        }
    }
}
