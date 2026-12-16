import Base
import Foundation

/// Builds one `BoardContext` per turn from closures over the app's stores. Nothing is cached between builds.
public struct BoardContextBuilder: Sendable {

    /// Folded from the canvas journal, the source of truth for authorship.
    public struct Provenance: Sendable, Equatable {
        /// `nil` when the journal row predates the author split.
        public var author: BoardContext.Author?
        public var lastEditedBy: BoardContext.Author?
        public var created: Date?
        public var updated: Date?

        public init(author: BoardContext.Author? = nil, lastEditedBy: BoardContext.Author? = nil,
                    created: Date? = nil, updated: Date? = nil) {
            self.author = author
            self.lastEditedBy = lastEditedBy
            self.created = created
            self.updated = updated
        }
    }

    public struct Sources: Sendable {
        public var turns: @Sendable () -> [ConversationMessage]
        public var topic: @Sendable () -> String?
        public var heldOffer: @Sendable () -> String?
        public var objects: @Sendable () -> [CanvasObject]
        public var provenance: @Sendable () -> [String: Provenance]
        public var editingSurface: @Sendable () -> String?
        public var changes: @Sendable () -> [ChangeLog.Event]
        public var filesInPlay: @Sendable () -> [BoardFile]
        public var recallPassages: @Sendable () -> [BoardPassage]
        public var pastes: @Sendable () -> [PastedItem]
        /// `nil` when no reader was started for it.
        public var pasteContent: @Sendable (PastedItem) -> PastedContent?
        public var lookups: @Sendable () -> [WorkRun]
        public var dispatches: @Sendable () -> [PendingDispatch]

        public init(turns: @escaping @Sendable () -> [ConversationMessage] = { [] },
                    topic: @escaping @Sendable () -> String? = { nil },
                    heldOffer: @escaping @Sendable () -> String? = { nil },
                    objects: @escaping @Sendable () -> [CanvasObject] = { [] },
                    provenance: @escaping @Sendable () -> [String: Provenance] = { [:] },
                    editingSurface: @escaping @Sendable () -> String? = { nil },
                    changes: @escaping @Sendable () -> [ChangeLog.Event] = { [] },
                    filesInPlay: @escaping @Sendable () -> [BoardFile] = { [] },
                    recallPassages: @escaping @Sendable () -> [BoardPassage] = { [] },
                    pastes: @escaping @Sendable () -> [PastedItem] = { [] },
                    pasteContent: @escaping @Sendable (PastedItem) -> PastedContent? = {
                        PastedContentStore.shared.content(islandID: $0.islandID)
                    },
                    lookups: @escaping @Sendable () -> [WorkRun] = { [] },
                    dispatches: @escaping @Sendable () -> [PendingDispatch] = { [] }) {
            self.turns = turns
            self.topic = topic
            self.heldOffer = heldOffer
            self.objects = objects
            self.provenance = provenance
            self.editingSurface = editingSurface
            self.changes = changes
            self.filesInPlay = filesInPlay
            self.recallPassages = recallPassages
            self.pastes = pastes
            self.pasteContent = pasteContent
            self.lookups = lookups
            self.dispatches = dispatches
        }
    }

    public var sources: Sources
    public var answeredWindow: TimeInterval

    public init(sources: Sources, answeredWindow: TimeInterval = WorkRun.answeredWindow) {
        self.sources = sources
        self.answeredWindow = answeredWindow
    }

    public func build(now: Date = Date()) -> BoardContext {
        let pastes = sources.pastes()
        return BoardContext(
            builtAt: now,
            conversation: BoardContext.Conversation(turns: sources.turns(), topic: sources.topic(),
                                                    heldOffer: sources.heldOffer()),
            board: Self.board(objects: Self.withoutPasteIslands(sources.objects(), pastes: pastes),
                              provenance: sources.provenance(),
                              editingSurface: sources.editingSurface()),
            changes: BoardContext.Changes(events: sources.changes()),
            facts: BoardContext.Facts(filesInPlay: sources.filesInPlay().map(Self.fact(file:)),
                                      recallPassages: sources.recallPassages().map(Self.fact(passage:)),
                                      pastes: pastes.map { Self.fact(paste: $0, content: sources.pasteContent($0)) }),
            work: Self.work(lookups: sources.lookups(), dispatches: sources.dispatches(),
                            now: now, answeredWindow: answeredWindow)
        )
    }

    // MARK: - Board

    /// Drops islands opened from a paste still in the conversation: the paste's fact already names it. A link's Preview stays.
    public static func withoutPasteIslands(_ objects: [CanvasObject], pastes: [PastedItem]) -> [CanvasObject] {
        let owned = Set(pastes.filter { $0.kind != .link }.map(\.islandID))
        guard !owned.isEmpty else { return objects }
        return objects.filter { !owned.contains($0.id) }
    }

    /// Hidden objects are left out. A document's edit target is `editingSurface` when on screen,
    /// else the only document on screen.
    public static func board(objects: [CanvasObject], provenance: [String: Provenance],
                             editingSurface: String? = nil) -> BoardContext.Board {
        let visible = objects.filter { !$0.hidden }.sorted { $0.id < $1.id }
        let onScreen = visible.filter { $0.island?.editable != nil && $0.island?.minimized == false }.map(\.id)
        let editTarget = editingSurface.flatMap { onScreen.contains($0) ? $0 : nil }
            ?? (onScreen.count == 1 ? onScreen[0] : nil)
        let labels = Dictionary(visible.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        let edges = visible.filter { $0.kind == .edge && $0.edge != nil }

        return BoardContext.Board(objects: visible.map { object in
            let known = provenance[object.id]
            let author = known?.author ?? BoardContext.Author.fallback(for: object)
            var connections: [BoardContext.Board.Connection] = []
            if object.kind == .edge, let edge = object.edge {
                connections = [
                    .init(objectID: edge.from, label: labels[edge.from] ?? nil, direction: .incoming,
                          edgeLabel: edge.edgeLabel),
                    .init(objectID: edge.to, label: labels[edge.to] ?? nil, direction: .outgoing,
                          edgeLabel: edge.edgeLabel),
                ]
            } else {
                for candidate in edges {
                    guard let edge = candidate.edge else { continue }
                    if edge.from == object.id {
                        connections.append(.init(objectID: edge.to, label: labels[edge.to] ?? nil,
                                                 direction: .outgoing, edgeLabel: edge.edgeLabel))
                    }
                    if edge.to == object.id {
                        connections.append(.init(objectID: edge.from, label: labels[edge.from] ?? nil,
                                                 direction: .incoming, edgeLabel: edge.edgeLabel))
                    }
                }
            }
            return BoardContext.Board.Object(
                id: object.id, label: object.label, kind: kindName(object.kind), author: author,
                lastEditedBy: known?.lastEditedBy ?? BoardContext.Author.fallback(for: object),
                created: known?.created, updated: known?.updated, connections: connections,
                document: object.island?.editable.map { editable in
                    .init(title: editable.title,
                          kindName: DocumentKinds.shipped.kind(editable.kindID)?.displayName ?? editable.kindID,
                          version: editable.version, markdown: editable.markdown,
                          onScreen: object.island?.minimized == false, isEditTarget: object.id == editTarget)
                })
        })
    }

    /// The first create names the author; later rows move `updated` and `lastEditedBy`; a delete forgets the object.
    public static func provenance(fromJournal events: [JournalEvent]) -> [String: Provenance] {
        var result: [String: Provenance] = [:]
        for event in events { fold(event, into: &result) }
        return result
    }

    /// Public so a live mirror can fold each row as appended instead of re-reading the journal.
    public static func fold(_ event: JournalEvent, into result: inout [String: Provenance]) {
        switch event.kind {
        case let .canvasObjectCreated(payload):
            let who = BoardContext.Author(journalValue: payload.author)
            if var existing = result[payload.objectID] {
                // The first writer stays the author.
                existing.lastEditedBy = who
                existing.updated = event.at
                result[payload.objectID] = existing
            } else {
                result[payload.objectID] = Provenance(author: who, lastEditedBy: who,
                                                      created: event.at, updated: event.at)
            }
        case let .canvasObjectUpdated(payload):
            // A view record or a refit on open is not an edit.
            guard CanvasWrite.isEdit(journalAuthor: payload.author) else { return }
            let who = BoardContext.Author(journalValue: payload.author)
            var existing = result[payload.objectID] ?? Provenance(author: who)
            existing.lastEditedBy = who
            existing.updated = event.at
            result[payload.objectID] = existing
        case let .canvasObjectDeleted(payload):
            result[payload.objectID] = nil
        default:
            return
        }
    }

    public static func kindName(_ kind: CanvasObject.Kind) -> String {
        switch kind {
        case .node: "node"
        case .edge: "edge"
        case .group: "group"
        case .note: "note"
        case .text: "text"
        case .island: "island"
        case let .unknown(raw): raw
        }
    }

    // MARK: - Facts

    public static func fact(file: BoardFile) -> BoardContext.Fact {
        BoardContext.Fact(title: file.title, text: file.text, source: file.path)
    }

    public static func fact(passage: BoardPassage) -> BoardContext.Fact {
        let chunk = passage.chunk
        let origin = chunk.provenance.isEmpty ? chunk.sourceID : chunk.provenance
        let source = chunk.locator.isEmpty ? origin : "\(origin) \(chunk.locator)"
        return BoardContext.Fact(title: chunk.title, text: passage.text, source: source)
    }

    /// The voice section keeps this fact whole: its text is the guard against describing an image never seen.
    public static let pastedImageTitle = "Pasted image"
    public static let pastedLinkTitle = "Pasted link"
    public static let pastedTextTitle = "Pasted text"

    /// Same as one document's text in the voice section (`BoardContextViews.voiceDocumentCharacters`).
    public static let pastedContentCharacters = 3000

    public static func fact(paste: PastedItem, content: PastedContent? = nil) -> BoardContext.Fact {
        switch paste.kind {
        case .link:
            let body = content.map { $0.promptText(limit: $0.factLimit(pastedContentCharacters)) }
                ?? "Content: not read; Bicycle has only the address."
            return BoardContext.Fact(title: pastedLinkTitle, text: body, source: paste.text)
        case .image:
            return BoardContext.Fact(title: pastedImageTitle,
                                     text: "Image file at \(paste.text). \(PastedItem.imageVisibilityGuard)",
                                     source: paste.text)
        case .text:
            return BoardContext.Fact(title: pastedTextTitle, text: paste.text, source: "pasted by the user")
        }
    }

    // MARK: - Work

    public static func work(lookups: [WorkRun], dispatches: [PendingDispatch], now: Date,
                            answeredWindow: TimeInterval) -> BoardContext.Work {
        var inFlight: [BoardContext.Work.Task] = []
        var answers: [BoardContext.Work.Answer] = []
        for run in lookups {
            switch run.state {
            case .queued:
                inFlight.append(.init(id: run.id.uuidString, kind: .lookup, state: .queued,
                                      brief: run.brief, startedAt: run.startedAt))
            case .running:
                inFlight.append(.init(id: run.id.uuidString, kind: .lookup, state: .running,
                                      brief: run.brief, startedAt: run.startedAt))
            case let .answered(answer):
                guard let finishedAt = run.finishedAt, now.timeIntervalSince(finishedAt) <= answeredWindow
                else { continue }
                answers.append(.init(id: run.id.uuidString, brief: run.brief, spoken: answer.spoken,
                                     finishedAt: finishedAt))
            default:
                continue
            }
        }
        for dispatch in dispatches {
            inFlight.append(.init(id: dispatch.token, kind: .dispatch, state: .running,
                                  brief: dispatch.brief, startedAt: dispatch.dispatchedAt))
        }
        return BoardContext.Work(inFlight: inFlight, finishedAnswers: answers)
    }
}
