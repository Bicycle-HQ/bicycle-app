import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// What one streaming island accumulates, and how it renders.
@MainActor
public protocol IslandDocumentSource {
    associatedtype Input
    /// What one ingest hands back to the owner: nothing for model text, the activity fact for an agent event.
    associatedtype Ingested = Void
    mutating func ingest(_ input: Input) -> Ingested
    func render() -> String
}

/// One island being written while its content streams: owns the 0.25 s throttle, the one trailing push, the dirty flag and the first-content trigger.
/// A trailing push holds the writer weakly and does nothing once it is closed.
@MainActor
public final class StreamingIslandWriter<Source: IslandDocumentSource> {

    /// `updateDocument` re-derives conversation edges on every call, so pushes are throttled; the trailing push lands within one interval.
    public static var pushInterval: TimeInterval { 0.25 }

    /// The one-shot first-content trigger: checked after every push, fired
    /// with the pushed text the first time `isReady` holds, then dropped.
    public struct FirstContent {
        let isReady: @MainActor (Source) -> Bool
        let fire: @MainActor (String) -> Void

        public init(isReady: @escaping @MainActor (Source) -> Bool, fire: @escaping @MainActor (String) -> Void) {
            self.isReady = isReady
            self.fire = fire
        }
    }

    public let board: UUID
    public let island: String
    public private(set) var source: Source
    /// false accumulates without showing: an amendment over an answer being read, or a repair pass.
    public private(set) var isShowing: Bool
    public private(set) var isDirty = false

    /// nil counts as infinitely long ago, so the first ingest pushes at once.
    private var lastPushAt: Date?
    /// Whether a trailing push is already armed — at most one in flight.
    private var pushScheduled = false
    private var isClosed = false
    private var firstContent: FirstContent?

    private let surfaces: any BoardSurfaces
    private let clock: () -> Date
    private let scheduler: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    /// The owner's own work after a push has landed (its trace line, its activity flush), called with the pushed text.
    private let onPushed: @MainActor (String) -> Void

    public init(
        board: UUID, island: String, source: Source, surfaces: any BoardSurfaces,
        showing: Bool = true,
        clock: @escaping () -> Date,
        scheduler: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void,
        onPushed: @escaping @MainActor (String) -> Void = { _ in },
        firstContent: FirstContent? = nil
    ) {
        self.board = board
        self.island = island
        self.source = source
        self.surfaces = surfaces
        self.isShowing = showing
        self.clock = clock
        self.scheduler = scheduler
        self.onPushed = onPushed
        self.firstContent = firstContent
    }

    @discardableResult
    public func ingest(_ input: Source.Input) -> Source.Ingested {
        let ingested = update { $0.ingest(input) }
        pushSoon()
        return ingested
    }

    /// Marks dirty without pushing, for an owner with more to do before the push.
    @discardableResult
    public func update<Result>(_ change: (inout Source) -> Result) -> Result {
        let result = change(&source)
        isDirty = true
        return result
    }

    /// Pushes at once when an interval has passed, else arms one trailing push; later changes ride it.
    public func pushSoon() {
        guard !isClosed, isShowing, !pushScheduled else { return }

        let elapsed = lastPushAt.map { clock().timeIntervalSince($0) } ?? .infinity
        if elapsed >= Self.pushInterval {
            push()
            return
        }

        pushScheduled = true
        scheduler(Self.pushInterval - elapsed) { [weak self] in
            guard let self, !self.isClosed else { return }
            self.pushScheduled = false
            if self.isDirty {
                self.push()
            }
        }
    }

    /// Pushes anything unpushed quietly (no `onPushed`, no first-content check), so a finishing run's journaled document never regresses.
    public func flush() {
        guard !isClosed, isShowing, isDirty, let surface = surfaces.surface(for: board) else { return }
        let text = source.render()
        surface.updateDocument(islandID: island, journal: false, title: nil) { $0.text = text }
        isDirty = false
    }

    /// Stops showing for the rest of this writer's life, lets `reset` empty
    /// the source, and forgets anything unpushed.
    public func silence(resetting reset: (inout Source) -> Void) {
        isShowing = false
        reset(&source)
        isDirty = false
    }

    /// The owner has dropped this stream. Nothing reaches the card after this.
    public func close() {
        isClosed = true
    }

    /// Unjournaled: no journal row per chunk.
    private func push() {
        guard !isClosed, isShowing, let surface = surfaces.surface(for: board) else { return }
        let text = source.render()
        surface.updateDocument(islandID: island, journal: false, title: nil) { $0.text = text }
        lastPushAt = clock()
        isDirty = false
        onPushed(text)
        guard let firstContent, firstContent.isReady(source) else { return }
        self.firstContent = nil
        firstContent.fire(text)
    }
}

// MARK: - The two sources

/// An authored island's stream, verbatim including the `SPOKEN:` line, which the author splits off at the end.
@MainActor
public struct AuthoredTextSource: IslandDocumentSource {
    public var buffer = ""
    public let fold: (statements: [String], rootID: String)?
    /// Read at every render: a video can start or finish while the job streams.
    public let video: @MainActor () -> IslandVideoBlock.State?

    public init(fold: (statements: [String], rootID: String)?,
                 video: @escaping @MainActor () -> IslandVideoBlock.State?) {
        self.fold = fold
        self.video = video
    }

    public mutating func ingest(_ chunk: String) { buffer += chunk }

    /// An open last statement still streams as one partial line.
    public func render() -> String {
        AuthoredTextSource.render(buffer, fold: fold, video: video())
    }

    /// The author's landings use this too, so a push and a landing never disagree.
    public static func render(
        _ text: String, fold: (statements: [String], rootID: String)?, video: IslandVideoBlock.State? = nil
    ) -> String {
        // Quoted names in a list stay as written: the island's parser knows which fields take references.
        let text = OpenUILang.oneStatementPerLine(text)
        let combined = fold.map { WorkingDocumentBuilder.combine(document: text, fold: $0) } ?? text
        guard let video else { return combined }
        return IslandVideoBlock.applying(video, to: combined)
    }
}

/// A working island's stream: agent events turned into a document by `WorkingDocumentBuilder`.
@MainActor
public struct AgentRunSource: IslandDocumentSource {
    /// The driver's clock reading, so the row's timestamp matches the instant silence is measured from.
    public struct Event {
        public let event: AgentStreamEvent
        public let at: Date
        public init(event: AgentStreamEvent, at: Date) {
            self.event = event
            self.at = at
        }
    }

    public var builder: WorkingDocumentBuilder

    public init(builder: WorkingDocumentBuilder) {
        self.builder = builder
    }

    public mutating func ingest(_ input: Event) -> ActivityFact? {
        builder.ingest(input.event, now: input.at)
    }

    public func render() -> String { builder.render() }
}
