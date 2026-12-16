import Base
import EmbeddingKit
import KnowledgeBase
import Work
import SwiftUI

struct MemorySettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var workingMemoryModel: WorkingMemoryModelChoice
    /// Why a choice cannot start; such a choice shows disabled, and the saved choice is never changed.
    @State private var blockers: [WorkingMemoryModelChoice: String] = [:]
    /// "" is the model's default.
    @State private var knowledgeBaseEffort: String
    @State private var workingMemoryEffort: String
    @State private var rerankMode: BoardRerankMode
    @State private var rerankBudget: Int

    init() {
        let loaded = AppSettings.current
        _workingMemoryModel = State(initialValue: WorkingMemoryModelChoice(stored: loaded.workingMemoryModel))
        _knowledgeBaseEffort = State(initialValue: loaded.knowledgeBaseEffort)
        _workingMemoryEffort = State(initialValue: loaded.workingMemoryEffort)
        let retrieval = AppSettings.boardRetrieval
        _rerankMode = State(initialValue: retrieval.rerankMode)
        _rerankBudget = State(initialValue: retrieval.jevRerankBudgetMilliseconds)
    }

    var body: some View {
        SettingsPageScroll(page: .memory) {
            SettingsSection(title: "Conversation") {
                SettingItem(label: "Knowledge base model", anchor: "memoryModel") {
                    Picker("Knowledge base model", selection: $workingMemoryModel) {
                        ForEach(memoryModelChoices, id: \.self) { choice in
                            Text(pickerLabel(choice)).tag(choice).disabled(blockers[choice] != nil)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .task { blockers = await Self.blockers(memoryModelChoices) }
                    .onChange(of: workingMemoryModel) { _, _ in
                        try? AppSettings.shared.set(.app, "workingMemoryModel", workingMemoryModel.stored ?? "")
                    }
                    Consequence("A model keeps what the voice agent knows about this board current: when "
                                + "the board is created, after each background job, and after turns when it "
                                + "needs updating. Matches the board calls Claude Opus or GPT-Sol by API, by each board's harness; choosing a "
                                + "specific model overrides it for all boards.")
                }

                SettingItem(label: "Reasoning effort for building the knowledge base", anchor: "knowledgeBaseEffort") {
                    Picker("Reasoning effort for building the knowledge base", selection: $knowledgeBaseEffort) {
                        ForEach(Self.choices(including: knowledgeBaseEffort, modelDefault: true), id: \.self) { value in
                            Text(Self.effortLabel(value)).tag(value)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .onChange(of: knowledgeBaseEffort) { _, _ in
                        try? AppSettings.shared.set(.app, "knowledgeBaseEffort", knowledgeBaseEffort)
                    }
                    Consequence("Used when the knowledge base is first built from the board's folder, and "
                                + "for the project overview and job records. Applies to the next run.")
                }

                SettingItem(label: "Reasoning effort for keeping it current", anchor: "workingMemoryEffort") {
                    Picker("Reasoning effort for keeping it current", selection: $workingMemoryEffort) {
                        ForEach(Self.choices(including: workingMemoryEffort, modelDefault: false), id: \.self) { value in
                            Text(Self.effortLabel(value)).tag(value)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .onChange(of: workingMemoryEffort) { _, _ in
                        try? AppSettings.shared.set(.app, "workingMemoryEffort", workingMemoryEffort)
                    }
                    Consequence("Used when the knowledge base is updated after each background job and "
                                + "after turns. Applies to the next update.")
                }
            }

            KnowledgeBasesSection()

            SettingsSection(title: "Board") {
                SettingItem(label: "Re-ranking", anchor: "rerank") {
                    let shown = BicycleAccount.shared.pendingParts.contains(.knowledgeBase) ? .jev : rerankMode
                    HStack(spacing: Space.md) {
                        Picker("Re-ranking", selection: Binding(get: { shown }, set: { choice in
                            BicycleAccount.shared.requireSignIn(.knowledgeBase(from: rerankMode), when: choice == .jev) {
                                rerankMode = choice
                            }
                        })) {
                            Text("On this Mac").tag(BoardRerankMode.local)
                            Text("Bicycle Cloud").tag(BoardRerankMode.jev)
                            Text("Off").tag(BoardRerankMode.off)
                        }
                        .labelsHidden()
                        .frame(maxWidth: 280)
                        BicycleMoveStatus(.knowledgeBase)
                    }
                    .onChange(of: rerankMode) { _, mode in
                        saveRerank()
                        if mode == .local { model.localModels.installIfMissing(ColbertReranker.spec) }
                    }
                    Consequence(rerankConsequence)
                    if rerankMode == .local {
                        LocalModelRow(spec: ColbertReranker.spec, label: "Re-ranking model",
                                      purpose: "Reorders passages on this Mac.")
                        if !localRerankerReady {
                            Consequence("Until the model is downloaded, passages are reordered over the network.",
                                        warns: true)
                        }
                    }
                }

                DocumentSearchSetting()

                SettingsAdvanced(anchor: "board.advanced") {
                    SettingItem(label: "Rerank budget") {
                        Stepper("\(rerankBudget) ms", value: $rerankBudget,
                                in: BoardRetrievalSettings.allowedJevBudget, step: 50)
                            .disabled(rerankMode == .off)
                            .onChange(of: rerankBudget) { _, _ in saveRerank() }
                        Consequence("Past the budget, the local order is used.")
                    }
                }
            }
        }
        .onAppear {
            // The Agent page can change this while Settings is open.
            workingMemoryModel = WorkingMemoryModelChoice(stored: AppSettings.current.workingMemoryModel)
        }
    }

    /// Includes a model id typed into the settings file so the picker is never blank.
    private var memoryModelChoices: [WorkingMemoryModelChoice] {
        let fixed = WorkingMemoryModelChoice.pickerChoices
        return fixed.contains(workingMemoryModel) ? fixed : fixed + [workingMemoryModel]
    }

    private func pickerLabel(_ choice: WorkingMemoryModelChoice) -> String {
        let name: String = if choice != .boardAgent { choice.label } else {
            switch AppSettings.baseHarness {
            case .codex: "Matches the board (GPT-Sol on new boards)"
            case .claude: "Matches the board (Claude Opus on new boards)"
            default: "Matches the board (default)"
            }
        }
        return blockers[choice].map { "\(name) \u{2014} \($0)" } ?? name
    }

    /// Judged for a new board on the base harness.
    private static func blockers(_ choices: [WorkingMemoryModelChoice]) async -> [WorkingMemoryModelChoice: String] {
        let board = Board.headless(name: "", cwd: "", agent: AppSettings.baseHarness)
        var found: [WorkingMemoryModelChoice: String] = [:]
        for choice in choices {
            found[choice] = await MemoryModelPlan.blocker(choice, board: board, settings: AppSettings.current,
                                                          accounts: AppRouteAccounts())
        }
        return found
    }

    /// Includes a value typed into the settings file so the picker is never blank. "Keeping it current" offers only low/medium/high: every route accepts those.
    private static func choices(including current: String, modelDefault: Bool) -> [String] {
        let fixed = modelDefault ? ["", "low", "medium", "high", "xhigh"] : ["low", "medium", "high"]
        return fixed.contains(current) ? fixed : fixed + [current]
    }

    private static func effortLabel(_ value: String) -> String {
        switch value {
        case "": return "Model default"
        case "low": return "Low"
        case "medium": return "Medium"
        case "high": return "High"
        case "xhigh": return "Extra high"
        default: return value
        }
    }

    private var rerankConsequence: String {
        switch rerankMode {
        case .local:
            "Puts the passages most likely to answer the question first, before the voice agent sees "
                + "them, with a small model on this Mac. Applies to the next conversation."
        case .jev:
            "Puts the passages most likely to answer the question first, before the voice agent sees "
                + "them. Bicycle reorders them over the network. Applies to the next conversation."
        case .off:
            "Passages reach the voice agent in search order. Applies to the next conversation."
        }
    }

    /// The fallback rule is `LocalFirstBoardReranker`'s; this only reports it.
    private var localRerankerReady: Bool {
        if case .installed = model.localModels.state(for: ColbertReranker.spec) { return true }
        return false
    }

    private func saveRerank() {
        AppSettings.setBoardRetrieval(AppSettings.boardRetrieval.with(
            rerankMode: rerankMode, jevRerankBudgetMilliseconds: rerankBudget))
    }
}
