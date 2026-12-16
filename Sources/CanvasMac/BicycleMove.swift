import Base
import KnowledgeBase
import Runtime

/// Built from the setting at the moment of choosing; parts already on Bicycle Cloud are left out.
struct BicycleMove: Equatable {
    enum Part: String, CaseIterable, Hashable {
        case listening, voice, conversation, islands, decisions, knowledgeBase

        var name: String {
            switch self {
            case .listening: "Listening"
            case .voice: "Voice"
            case .conversation: "Conversation"
            case .islands: "Islands"
            case .decisions: "Decisions"
            case .knowledgeBase: "Knowledge base"
            }
        }

        var inSentence: String {
            switch self {
            case .listening: "listening"
            case .voice: "the voice"
            case .conversation: "the conversation"
            case .islands: "islands"
            case .decisions: "decisions"
            case .knowledgeBase: "knowledge base re-ranking"
            }
        }

        var isPlural: Bool { self == .islands || self == .decisions }

        var leaves: String {
            switch self {
            case .listening:
                "Your voice audio will be sent to Bicycle Cloud to turn into text."
            case .voice:
                "The text of each reply will be sent to Bicycle Cloud to be spoken."
            case .conversation:
                "What you say, the conversation so far and this board's context will be sent to Bicycle Cloud to write replies."
            case .islands:
                "What each island answers and the material for it will be sent to Bicycle Cloud to lay it out."
            case .decisions:
                "Your words and the recent conversation will be sent to Bicycle Cloud to decide when to send work to an agent."
            case .knowledgeBase:
                "Your question and the passages found on this board will be sent to Bicycle Cloud to reorder."
            }
        }
    }

    struct Item: Equatable {
        var part: Part
        var from: String
        var stays: String
    }

    var items: [Item]
    /// Choosing a part that moves nothing still cancels a waiting move for it.
    var touched: Set<Part>

    var parts: Set<Part> { Set(items.map(\.part)) }
    var isEmpty: Bool { items.isEmpty }

    var heading: String {
        guard items.count == 1, let only = items.first else { return "Sign in to move these to Bicycle Cloud" }
        return "Sign in to move \(only.part.inSentence) to Bicycle Cloud"
    }

    var ifClosed: String {
        guard items.count == 1, let only = items.first else {
            return "If you close this, these stay where they are."
        }
        return "If you close this, \(only.part.inSentence) \(only.part.isPlural ? "stay" : "stays") \(only.stays)."
    }

    func merging(_ other: BicycleMove) -> BicycleMove {
        BicycleMove(items: items.filter { !other.parts.contains($0.part) } + other.items,
                  touched: touched.union(other.touched))
    }

    func removing(_ parts: Set<Part>) -> BicycleMove {
        BicycleMove(items: items.filter { !parts.contains($0.part) }, touched: touched.subtracting(parts))
    }

    private static let onThisMac = "on this Mac"

    private init(items: [Item], touched: Set<Part>) {
        self.items = items
        self.touched = touched.union(items.map(\.part))
    }

    private init(_ part: Part, _ item: Item?) {
        self.init(items: item.map { [$0] } ?? [], touched: [part])
    }

    // MARK: - From each setting

    static func listening(from current: ASRModelChoice) -> BicycleMove {
        let from: String? = switch current {
        case .bicycleCloud: nil
        case .eou: "English recognition on this Mac"
        case .nemotron: "Multilingual recognition on this Mac"
        case .parakeet: "Batch recognition on this Mac"
        }
        return BicycleMove(.listening, from.map { Item(part: .listening, from: $0, stays: onThisMac) })
    }

    static func voice(from current: TTSEngineChoice) -> BicycleMove {
        let from: String? = switch current {
        case .bicycle: nil
        case .pocket: "Natural voice on this Mac"
        case .system: "Instant voice on this Mac"
        }
        return BicycleMove(.voice, from.map { Item(part: .voice, from: $0, stays: onThisMac) })
    }

    static func conversation(from current: ConversationRoute) -> BicycleMove {
        let place: String? = switch current {
        case .bicycleCloud: nil
        case .claudeAccount: "your Claude account"
        case .chatGPTAccount: "your ChatGPT account"
        case .openAIAPIKey: "your OpenAI API key"
        case .ownEndpoint: "your own endpoint"
        case .cursorAccount: "your Cursor account"
        }
        return BicycleMove(.conversation, place.map { Item(part: .conversation, from: capitalised($0), stays: "on \($0)") })
    }

    static func islands(from current: IslandRoute) -> BicycleMove {
        let place: String? = switch current {
        case .bicycleCloud: nil
        case .claudeAccount: "your Claude account"
        case .chatGPTAccount: "your ChatGPT account"
        case .ownEndpoint: "your own endpoint"
        }
        return BicycleMove(.islands, place.map { Item(part: .islands, from: capitalised($0), stays: "on \($0)") })
    }

    static func decisions(from current: DecisionRoute) -> BicycleMove {
        switch current {
        case .bicycleCloud: BicycleMove(.decisions, nil)
        case .ownEndpoint: BicycleMove(.decisions, Item(part: .decisions, from: "Your own endpoint", stays: "on your own endpoint"))
        }
    }

    static func knowledgeBase(from current: BoardRerankMode) -> BicycleMove {
        switch current {
        case .jev: BicycleMove(.knowledgeBase, nil)
        case .local: BicycleMove(.knowledgeBase, Item(part: .knowledgeBase, from: "Re-ranking on this Mac", stays: onThisMac))
        case .off: BicycleMove(.knowledgeBase, Item(part: .knowledgeBase, from: "Re-ranking off", stays: "off"))
        }
    }

    /// A preset sets all five parts, so it touches all five even when it moves none.
    static func preset(_ preset: SettingsPreset, over snapshot: SettingsSnapshot) -> BicycleMove {
        guard let target = preset.values else { return BicycleMove(items: [], touched: []) }
        let current = PresetControlledSettings(snapshot)
        var items: [Item] = []
        if target.recognition == .bicycleCloud { items += listening(from: current.recognition).items }
        if target.voiceEngine == .bicycle { items += voice(from: current.voiceEngine).items }
        if target.conversation == .bicycleCloud { items += conversation(from: current.conversation).items }
        if target.islands == .bicycleCloud { items += islands(from: current.islands).items }
        if target.decisions == .bicycleCloud { items += decisions(from: current.decisions).items }
        return BicycleMove(items: items, touched: [.listening, .voice, .conversation, .islands, .decisions])
    }

    static func parts(of preset: SettingsPreset) -> Set<Part> {
        guard let target = preset.values else { return [] }
        var parts: Set<Part> = []
        if target.recognition == .bicycleCloud { parts.insert(.listening) }
        if target.voiceEngine == .bicycle { parts.insert(.voice) }
        if target.conversation == .bicycleCloud { parts.insert(.conversation) }
        if target.islands == .bicycleCloud { parts.insert(.islands) }
        if target.decisions == .bicycleCloud { parts.insert(.decisions) }
        return parts
    }

    private static func capitalised(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}
