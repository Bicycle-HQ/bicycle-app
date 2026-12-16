import Base
import SwiftUI
import Work

struct KnowledgeBasesSection: View {
    @Environment(AppModel.self) private var model
    @State private var bases: [KnowledgeBaseSummary] = []
    @State private var rebuilding: KnowledgeBaseSummary?

    var body: some View {
        SettingsSection(title: "Knowledge bases") {
            if bases.isEmpty {
                Consequence("No repository has a knowledge base yet. One is built when a board opens on a folder.")
            }
            ForEach(bases) { base in
                KnowledgeBaseRow(base: base, onModel: { producer in
                    model.manager.setKnowledgeBaseModel(repoID: base.repoID, producer: producer)
                    reload()
                }, onRebuild: { rebuilding = base })
            }
        }
        .onAppear(perform: reload)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                reload()
            }
        }
        .confirmationDialog(
            rebuilding.map { "Rebuild the knowledge base for \($0.name)?" } ?? "",
            isPresented: Binding(get: { rebuilding != nil }, set: { if !$0 { rebuilding = nil } })
        ) {
            Button("Rebuild knowledge base", role: .destructive) {
                if let base = rebuilding { model.manager.rebuildKnowledgeBase(repoID: base.repoID) }
                rebuilding = nil
            }
            Button("Cancel", role: .cancel) { rebuilding = nil }
        } message: {
            Text("Every note is written again with the current model. Agents run on the whole repository.")
        }
    }

    private func reload() { bases = model.manager.knowledgeBases() }
}

private struct KnowledgeBaseRow: View {
    let base: KnowledgeBaseSummary
    let onModel: (RepoRecord.Producer) -> Void
    let onRebuild: () -> Void

    var body: some View {
        SettingItem(label: base.name) {
            Text(base.statusLine(now: Date()) ?? "Not indexed yet")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: Space.sm) {
                Picker("Knowledge base model", selection: Binding(
                    get: { choice },
                    set: { onModel(producer(choice: $0, effort: base.producer?.effort)) }
                )) {
                    ForEach(choices, id: \.self) { Text($0.label).tag($0) }
                }
                .frame(maxWidth: 240)
                Picker("Effort", selection: Binding(
                    get: { base.producer?.effort ?? "" },
                    set: { onModel(producer(choice: choice, effort: $0.isEmpty ? nil : $0)) }
                )) {
                    ForEach(efforts, id: \.self) { Text(Self.effortLabel($0)).tag($0) }
                }
                .frame(maxWidth: 180)
            }
            Consequence("Rebuild writes the whole knowledge base again with this model.")
            Button("Rebuild knowledge base", action: onRebuild)
        }
    }

    private var choice: WorkingMemoryModelChoice {
        WorkingMemoryModelChoice(stored: base.producer?.model)
    }

    /// Includes the stored one so the picker never shows blank.
    private var choices: [WorkingMemoryModelChoice] {
        let fixed = WorkingMemoryModelChoice.pickerChoices.filter { $0 != .boardAgent }
        return fixed.contains(choice) || choice == .boardAgent ? fixed : fixed + [choice]
    }

    private var efforts: [String] {
        let fixed = ["", "low", "medium", "high", "xhigh"]
        let current = base.producer?.effort ?? ""
        return fixed.contains(current) ? fixed : fixed + [current]
    }

    private func producer(choice: WorkingMemoryModelChoice, effort: String?) -> RepoRecord.Producer {
        let harness: String
        let modelID: String?
        switch choice {
        case .claudeOpus: (harness, modelID) = ("claude", WorkingMemoryModelChoice.claudeOpusModel)
        case .gptSol: (harness, modelID) = ("codex", WorkingMemoryModelChoice.gptSolModel)
        case .claudeSonnet55, .claudeSonnet, .claudeHaiku: (harness, modelID) = ("claude", choice.stored)
        case .gptTerra: (harness, modelID) = ("codex", ModelCatalog.ID.gpt56Terra)
        case let .custom(id): (harness, modelID) = (base.producer?.harness ?? "claude", id)
        case .boardAgent: (harness, modelID) = (base.producer?.harness ?? "claude", base.producer?.model)
        }
        // An API route serves one model; a different model runs on its agent CLI.
        let sameModel = harness == base.producer?.harness && modelID == base.producer?.model
        return RepoRecord.Producer(harness: harness, model: modelID, effort: effort,
                                   route: sameModel ? base.producer?.route : "cli")
    }

    private static func effortLabel(_ value: String) -> String {
        switch value {
        case "": "Model default"
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh": "Extra high"
        default: value
        }
    }
}
