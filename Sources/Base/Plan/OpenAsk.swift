import Foundation

// Where asks live: on their turn's record (`TurnRecord.WaitsOn.asks`). The journal saves that record with the board
// (`TurnRecordLedger.recordTurn`) and `TurnRecords.restore` reads it back when the board opens. One store, no copy.
// Beyond the shared spec: `Decide.Offer.choices` names choice buttons; `AskPress` and `Decide.Turn.pressed` carry a press.

/// One button of an ask.
public struct AskAction: Codable, Hashable, Sendable {
    /// Stable: `yesID`, `noID` or `chooseID(key)`.
    public let id: String
    /// Button text, 1–4 words.
    public let label: String
    /// One primary action per ask.
    public let primary: Bool

    public init(id: String, label: String, primary: Bool) {
        self.id = id
        self.label = label
        self.primary = primary
    }

    public static let yesID = "yes"
    public static let noID = "no"
    /// A reply in words to a choice ask that names no single button.
    public static let saidID = "said"

    public static func chooseID(_ key: String) -> String { choosePrefix + key }

    public static func choiceKey(_ id: String) -> String? {
        id.hasPrefix(choosePrefix) ? String(id.dropFirst(choosePrefix.count)) : nil
    }

    private static let choosePrefix = "choose:"
}

/// A question Bicycle asked the person; it stays open until it is answered.
public struct OpenAsk: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let boardID: UUID
    /// The question as asked.
    public let text: String
    public let actions: [AskAction]
    /// The island or card it is about, if any.
    public let place: String?
    public let createdAt: Date
    /// Nil while open.
    public var answer: Answer?

    public struct Answer: Codable, Hashable, Sendable {
        public let actionID: String
        public let source: Decide.TurnSource
        public let at: Date

        public init(actionID: String, source: Decide.TurnSource, at: Date = Date()) {
            self.actionID = actionID
            self.source = source
            self.at = at
        }
    }

    public var isOpen: Bool { answer == nil }

    public init(id: UUID = UUID(), boardID: UUID, text: String, actions: [AskAction], place: String?,
                createdAt: Date, answer: Answer? = nil) {
        self.id = id
        self.boardID = boardID
        self.text = text
        self.actions = actions
        self.place = place
        self.createdAt = createdAt
        self.answer = answer
    }

    /// The action a reply in words answers with: yes or no on a yes/no ask, `saidID` otherwise.
    public func actionID(for reply: Decide.OfferReply) -> String {
        guard actions.map(\.id) == [AskAction.yesID, AskAction.noID] else { return AskAction.saidID }
        return reply == .accept ? AskAction.yesID : AskAction.noID
    }

    /// Asks on turns with no board.
    public static let noBoard = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

/// A press of one ask button, carried by its turn to Decide.
public struct AskPress: Codable, Hashable, Sendable {
    public let askID: UUID
    public let actionID: String

    public init(askID: UUID, actionID: String) {
        self.askID = askID
        self.actionID = actionID
    }

    private static let prefix = "ask:"

    /// An island button's `@ToAssistant` words for this press; the island router reads them, never a turn.
    public var wire: String { Self.prefix + askID.uuidString + "/" + actionID }

    /// `nil` for any other words.
    public static func read(_ message: String) -> AskPress? {
        let words = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.hasPrefix(prefix), let slash = words.firstIndex(of: "/") else { return nil }
        let id = words[words.index(words.startIndex, offsetBy: prefix.count)..<slash]
        let action = String(words[words.index(after: slash)...])
        guard let askID = UUID(uuidString: String(id)), !action.isEmpty else { return nil }
        return AskPress(askID: askID, actionID: action)
    }

    /// The chat record of a pressed turn.
    public static let chatPrefix = "[pressed] "

    /// How the chat shows a pressed turn; `nil` for words the person said or typed.
    public static func chatLine(_ record: String) -> String? {
        guard record.hasPrefix(chatPrefix) else { return nil }
        let words = String(record.dropFirst(chatPrefix.count))
        if case let .answer(_, value)? = LoopClick(words), !value.isEmpty { return "You chose \(value)" }
        let label = words.trimmingCharacters(in: .whitespacesAndNewlines)
        return "You pressed \(label.hasSuffix(".") ? String(label.dropLast()) : label)"
    }
}

extension Decide.OfferKind {
    /// The buttons this question offers; empty for kinds only words answer.
    public var actions: [AskAction] { actions(choices: nil) }

    /// `choices`: the options Decide named when it asked, which label choice buttons.
    func actions(choices: [JevAnswers.Option]?) -> [AskAction] {
        func yesNo(_ yes: String, _ no: String) -> [AskAction] {
            [AskAction(id: AskAction.yesID, label: yes, primary: true),
             AskAction(id: AskAction.noID, label: no, primary: false)]
        }
        func choose(_ options: [JevAnswers.Option]) -> [AskAction] {
            options.enumerated().map { index, option in
                AskAction(id: AskAction.chooseID(option.key), label: option.label, primary: index == 0)
            }
        }
        switch self {
        case .sendAgent: return yesNo("Send an agent", "Not now")
        case .consent: return yesNo("Go ahead", "Not now")
        case .look: return yesNo("Show me", "No")
        case .restartWalk: return yesNo("Walk again", "No")
        case .meaning: return yesNo("Yes", "No")
        case .continueWalk: return yesNo("Keep going", "Stop here")
        case .drawOnWhiteboard, .drawOnBoard: return yesNo("Draw it", "No")
        case .lookUpInProject: return yesNo("Look it up", "No")
        case .walkOrFresh: return yesNo("Walk it", "Explain fresh")
        case .addToTaskOrNew: return yesNo("Add to it", "Start new")
        case .walkFlowchart: return yesNo("Walk me through", "Not now")
        case .changeMap: return yesNo("Map it", "Not now")
        case let .stopTask(task): return task == nil ? [] : yesNo("Stop it", "Keep going")
        case .openInBrowser: return yesNo("Open it", "No")
        case .operateOnWebsite: return yesNo("Do it", "No")
        case .diveIntoPullRequest: return yesNo("Explain it", "Not now")
        case .decideFork: return yesNo("Help me decide", "Not now")
        case .sendLoopBrief: return yesNo("Send the brief", "Not yet")
        case .dropLoopForWork: return yesNo("Start this", "Keep current")
        case let .choosePart(_, options, _, _): return choose(options)
        // A pack can offer a dozen ways deeper; the person can still say any of them.
        case let .waysDeeper(_, options, _): return choose(Array(options.prefix(Self.waysDeeperButtons)))
        case let .agentQuestion(question): return choose(question.options)
        case .brainstormOrOneShot:
            return choose([JevAnswers.Option(key: "brainstorm", label: "Brainstorm"),
                           JevAnswers.Option(key: "one_shot", label: "Just do it")])
        case let .chooseAction(first, second, _):
            return choose(choices ?? [first, second].map { JevAnswers.Option(key: $0, label: Self.spoken($0)) })
        case let .chooseIsland(first, second, _, _):
            return choose(choices ?? [JevAnswers.Option(key: first, label: "The first"),
                                      JevAnswers.Option(key: second, label: "The second")])
        case .askTask, .route, .guide: return []
        }
    }

    /// The most buttons a ways-deeper offer shows.
    static let waysDeeperButtons = 3

    private static func spoken(_ key: String) -> String {
        let words = key.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

extension Decide.Offer {
    public var actions: [AskAction] { kind.actions(choices: choices) }

    /// A work ask that the work, once sent, answers.
    public var answeredByWork: Bool {
        switch kind {
        case .sendAgent, .askTask, .route, .stopTask: true
        default: false
        }
    }
}
