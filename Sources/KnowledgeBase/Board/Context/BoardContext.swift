import Base
import Foundation

/// Everything a board's models are told, built once per turn, so the voice, Jev, the author and collaboration cannot disagree.
public struct BoardContext: Sendable, Equatable {

    /// Splits `CanvasObject.Author`'s model by who held the pen; `voiceLegacy` drawings remain on old boards.
    public enum Author: String, Sendable, Equatable, CaseIterable {
        case user
        case collaboration
        case author
        case voiceLegacy = "voice-legacy"

        /// `"model"` (rows before the split) is `nil`, so the caller uses `fallback(for:)`.
        public init?(journalValue: String) {
            switch journalValue {
            case "user": self = .user
            case "collaboration": self = .collaboration
            case "author": self = .author
            case "voice-legacy", "voiceLegacy": self = .voiceLegacy
            default: return nil
            }
        }

        /// An island a model wrote is the author's; anything else a model drew is the old voice draw tool's.
        public static func fallback(for object: CanvasObject) -> Author {
            switch object.author {
            case .user: return .user
            case .model: return object.kind == .island ? .author : .voiceLegacy
            }
        }
    }

    public struct Conversation: Sendable, Equatable {
        public var turns: [ConversationMessage]
        public var topic: String?
        public var heldOffer: String?

        public init(turns: [ConversationMessage] = [], topic: String? = nil, heldOffer: String? = nil) {
            self.turns = turns
            self.topic = topic
            self.heldOffer = heldOffer
        }
    }

    public struct Board: Sendable, Equatable {
        public struct Connection: Sendable, Equatable {
            public enum Direction: String, Sendable, Equatable {
                case outgoing, incoming
            }
            public var objectID: String
            public var label: String?
            public var direction: Direction
            public var edgeLabel: String?

            public init(objectID: String, label: String?, direction: Direction, edgeLabel: String? = nil) {
                self.objectID = objectID
                self.label = label
                self.direction = direction
                self.edgeLabel = edgeLabel
            }
        }

        public struct DocumentText: Sendable, Equatable {
            public var title: String
            public var kindName: String
            public var version: Int
            public var markdown: String
            /// Only a document on screen has its Markdown in the voice prompt.
            public var onScreen: Bool
            public var isEditTarget: Bool

            public init(title: String, kindName: String, version: Int, markdown: String,
                        onScreen: Bool = true, isEditTarget: Bool = false) {
                self.title = title
                self.kindName = kindName
                self.version = version
                self.markdown = markdown
                self.onScreen = onScreen
                self.isEditTarget = isEditTarget
            }
        }

        public struct Object: Sendable, Equatable {
            public var id: String
            public var label: String?
            public var kind: String
            /// A later edit by someone else changes `lastEditedBy`, not this.
            public var author: Author
            public var lastEditedBy: Author
            public var created: Date?
            public var updated: Date?
            public var connections: [Connection]
            public var document: DocumentText?

            public init(id: String, label: String?, kind: String, author: Author, lastEditedBy: Author? = nil,
                        created: Date? = nil, updated: Date? = nil, connections: [Connection] = [],
                        document: DocumentText? = nil) {
                self.document = document
                self.id = id
                self.label = label
                self.kind = kind
                self.author = author
                self.lastEditedBy = lastEditedBy ?? author
                self.created = created
                self.updated = updated
                self.connections = connections
            }
        }

        public var objects: [Object]

        public init(objects: [Object] = []) {
            self.objects = objects
        }

        public subscript(id: String) -> Object? { objects.first { $0.id == id } }
    }

    public struct Changes: Sendable, Equatable {
        public var events: [ChangeLog.Event]

        public init(events: [ChangeLog.Event] = []) {
            self.events = events
        }
    }

    public struct Fact: Sendable, Equatable {
        public var title: String
        public var text: String
        public var source: String

        public init(title: String, text: String, source: String) {
            self.title = title
            self.text = text
            self.source = source
        }
    }

    public struct Facts: Sendable, Equatable {
        public var previewSelection: PreviewSelection? = nil
        public var projectLayout: Fact?
        public var filesInPlay: [Fact]
        public var recallPassages: [Fact]
        public var pastes: [Fact]

        public init(filesInPlay: [Fact] = [], recallPassages: [Fact] = [], pastes: [Fact] = [], projectLayout: Fact? = nil) {
            self.projectLayout = projectLayout
            self.filesInPlay = filesInPlay
            self.recallPassages = recallPassages
            self.pastes = pastes
        }

        public var isEmpty: Bool { previewSelection == nil && projectLayout == nil && filesInPlay.isEmpty && recallPassages.isEmpty && pastes.isEmpty }
    }

    public struct Work: Sendable, Equatable {
        public struct Task: Sendable, Equatable {
            public enum Kind: String, Sendable, Equatable { case lookup, dispatch }
            public enum State: String, Sendable, Equatable { case queued, running }
            public var id: String
            public var kind: Kind
            public var state: State
            public var brief: String
            public var startedAt: Date

            public init(id: String, kind: Kind, state: State, brief: String, startedAt: Date) {
                self.id = id
                self.kind = kind
                self.state = state
                self.brief = brief
                self.startedAt = startedAt
            }
        }

        public struct Answer: Sendable, Equatable {
            public var id: String
            public var brief: String
            public var spoken: String
            public var finishedAt: Date

            public init(id: String, brief: String, spoken: String, finishedAt: Date) {
                self.id = id
                self.brief = brief
                self.spoken = spoken
                self.finishedAt = finishedAt
            }
        }

        public var inFlight: [Task]
        public var finishedAnswers: [Answer]

        public init(inFlight: [Task] = [], finishedAnswers: [Answer] = []) {
            self.inFlight = inFlight
            self.finishedAnswers = finishedAnswers
        }
    }

    public var builtAt: Date
    public var conversation: Conversation
    public var board: Board
    public var changes: Changes
    public var facts: Facts
    public var work: Work

    public init(builtAt: Date, conversation: Conversation = Conversation(), board: Board = Board(),
                changes: Changes = Changes(), facts: Facts = Facts(), work: Work = Work()) {
        self.builtAt = builtAt
        self.conversation = conversation
        self.board = board
        self.changes = changes
        self.facts = facts
        self.work = work
    }
}
