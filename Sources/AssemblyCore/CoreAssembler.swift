import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import PerceiveCore
import Compose
import Stage

public struct CoreAssemblerSettings: Sendable, Equatable {
    /// Fast Mode gateway by default: the web's only model provider.
    public var credential: VoiceCredential
    public var model: String
    /// The Mac's text-only lane writes a typed reply; `true` speaks it through the host.
    public var speakTypedReplies: Bool
    /// The page plays speech, so the core only reports it.
    public var ttsVoice: String
    /// `quick`, `standard` or `deep`; `auto` and `full` read as `standard` and `deep`.
    public var teachingDepth: String
    public var skillPacks: [String]?
    /// The page draws captions, so the core only reports it.
    public var captions: Bool
    public var unsureBand: UnsureBandChoice = .answer

    /// The GitHub repo each board works in, as `owner/name`, keyed by lowercase board id. The
    /// agent's run clones it, so code questions may go there.
    public var boardRepos: [String: String] = [:]

    /// Each ready repo's knowledge base, keyed by lowercase `owner/name`; the engine indexes it
    /// with the shared retrieval index.
    public var repoKnowledge: [String: KnowledgeBaseAnswer] = [:]

    public func repo(for boardID: UUID?) -> String? {
        boardID.flatMap { boardRepos[$0.uuidString.lowercased()] }
    }

    public static let teachingDepths = ["quick", "standard", "deep"]
    static let depthAliases = ["auto": "standard", "full": "deep"]

    public init(credential: VoiceCredential = FastMode.credential, model: String = FastMode.modelID,
                speakTypedReplies: Bool = false, ttsVoice: String = BicycleCloudVoice.defaultID,
                teachingDepth: String = "standard", skillPacks: [String]? = nil, captions: Bool = true) {
        self.credential = credential
        self.model = model
        self.speakTypedReplies = speakTypedReplies
        self.ttsVoice = ttsVoice
        self.teachingDepth = teachingDepth
        self.skillPacks = skillPacks
        self.captions = captions
    }

    /// Every other key is the host's.
    public mutating func apply(_ settings: CoreSettings) {
        if case let .bool(value)? = settings.values["speakTypedReplies"] { speakTypedReplies = value }
        if case let .string(value)? = settings.values["voiceModel"], !value.isEmpty { model = value }
        if case let .string(value)? = settings.values["ttsVoice"], !value.isEmpty { ttsVoice = value }
        if case let .string(raw)? = settings.values["teachingDepth"] {
            let value = Self.depthAliases[raw] ?? raw
            if Self.teachingDepths.contains(value) { teachingDepth = value }
        }
        if case let .array(values)? = settings.values["skillPacks"] {
            skillPacks = values.compactMap { if case let .string(id) = $0 { id } else { nil } }
        }
        if case let .bool(value)? = settings.values["captions"] { captions = value }
        if case let .string(raw)? = settings.values[UnsureBandChoice.storageKey] {
            unsureBand = UnsureBandChoice(stored: raw)
        }
        if case let .object(map)? = settings.values["boardRepos"] {
            boardRepos = map.reduce(into: [:]) { out, pair in
                if case let .string(repo) = pair.value, !repo.isEmpty { out[pair.key.lowercased()] = repo }
            }
        }
        if case let .object(map)? = settings.values["repoKnowledge"] {
            repoKnowledge = map.reduce(into: [:]) { out, pair in
                guard let data = try? JSONEncoder().encode(pair.value),
                      let answer = try? JSONDecoder().decode(KnowledgeBaseAnswer.self, from: data) else { return }
                out[pair.key.lowercased()] = answer
            }
        }
    }

    public func effective(merging personal: CoreSettings) -> CoreSettings {
        var values = personal.values
        values["speakTypedReplies"] = .bool(speakTypedReplies)
        values["voiceModel"] = .string(model)
        values["ttsVoice"] = .string(ttsVoice)
        values["teachingDepth"] = .string(teachingDepth)
        values["skillPacks"] = .array((skillPacks ?? []).map(JSONValue.string))
        values["captions"] = .bool(captions)
        values[UnsureBandChoice.storageKey] = .string(unsureBand.rawValue)
        return CoreSettings(values)
    }

    /// `nil` at `standard`.
    public var teachingDepthLine: String? {
        switch teachingDepth {
        case "quick":
            "The person asked for quick answers: draw the tiny example and walk it, then at most one sentence of"
                + " theory. Stop there."
        case "deep":
            "The person asked for full depth: after the tiny example and its walk, give the intuition, the definition"
                + " and the math, in that order."
        default: nil
        }
    }
}

/// One wiring for both hosts; the Mac uses it for boards a remote device holds.
public enum CoreAssembler {
    /// `router` `nil`: `CoreTurnRouter` with no System One route; its voice-model fallback answers through `capabilities.models`.
    @MainActor
    public static func make(capabilities: CapabilitySet, settings: CoreAssemblerSettings = CoreAssemblerSettings(),
                            skills: [String: Data] = [:],
                            router: (any VoiceTurnRouting)? = nil, openUIPrompt: String = "") -> BicycleEngine {
        if !skills.isEmpty { PresentationSkillRegistry.shared.load(packs: skills) }
        return BicycleEngine(capabilities: capabilities, settings: settings, router: router,
                             openUIPrompt: openUIPrompt)
    }

    /// A block the host has nothing for (pastes, whiteboard selection, work in flight) is left out, as on the Mac.
    public static func voiceContext(board record: BoardContext? = nil, boardID: UUID? = nil,
                                    memory: WorkingMemory? = nil, teachingDepth: String? = nil,
                                    capabilities: CapabilityFlags = .mac,
                                    pastedItems: [PastedItem] = [],
                                    sketchSelection: [SketchSelection] = [],
                                    inFlight: String? = nil, repo: String? = nil,
                                    repoIndexed: Bool = false) -> VoiceContext.Assembled {
        VoiceContext.layout(memory: memory, inFlight: inFlight, sketchSelection: sketchSelection,
                            pastedItems: pastedItems, boardContext: record,
                            guide: guideBlock(boardID: boardID),
                            capabilityLine: capabilityLine(capabilities, boardID: boardID, repo: repo,
                                                           repoIndexed: repoIndexed),
                            teachingDepth: teachingDepth)
    }

    /// As the Mac's `VoiceModel` builds it: the skill's voice block, then the board's general plan.
    public static func guideBlock(boardID: UUID?) -> String? {
        guard let boardID else { return nil }
        let parts = [PresentationSkillRegistry.shared.voiceBlock(board: boardID),
                     GeneralPlanStore.shared.voiceBlock(board: boardID)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// `nil` when the host has both agents and sources. `repo` is the GitHub repo the open board
    /// works in (web).
    public static func capabilityLine(_ capabilities: CapabilityFlags, boardID: UUID? = nil, repo: String? = nil,
                                      repoIndexed: Bool = false) -> String? {
        if let repo {
            if capabilities.hasAgents, repoIndexed {
                return "This board works in the GitHub repo \(repo). The person's agent has it cloned and can read"
                    + " every file. Passages from the repo's knowledge base come with each turn: answer questions"
                    + " about what the project is, its parts, how they connect and its main flows from them, now."
                    + " For a specific detail they do not cover (a function, a line, a default, a bug), send the"
                    + " question to the agent with sendToSession; never guess it or ask them to paste code."
            }
            if capabilities.hasAgents {
                return "This board works in the GitHub repo \(repo). The person's agent has it cloned and can read"
                    + " every file. For any question about this repo's code, architecture or behaviour, send it to"
                    + " the agent with sendToSession; never answer it from memory or ask them to paste code."
            }
            return "This board is linked to the GitHub repo \(repo), but no agent is connected, so you cannot read it."
                + " If the answer depends on its code, tell them to connect Claude in Settings."
        }
        var lines: [String] = []
        if !capabilities.hasAgents {
            lines.append("No agents run here: never offer to send an agent, start a task, or do work in the background,"
                         + " and never say work has started. Answer the question yourself, now.")
        }
        if !capabilities.hasSources, let boardID,
           let held = PullRequestMaterialStore.shared.entry(board: boardID), held.pr.kind == .pullRequest {
            lines.append("You cannot see the person's files or folders: never offer to look in them. You do see"
                         + " \(held.pr.shortName) on this board: its description, changed files, commits, comments"
                         + " and diff. Answer about it from those.")
        } else if !capabilities.hasSources {
            lines.append("You cannot see the person's files, folders or repositories: never offer to look in them."
                         + (capabilities.hasFolders
                            ? " If the answer depends on their code, say what you would need them to paste."
                            : " If the answer depends on their code, tell them to add its GitHub repo with New repo in the"
                            + " sidebar, then ask again; this board has no repo yet."))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}
