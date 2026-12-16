import Foundation

/// `CanvasObject`s keyed by id, with optimistic concurrency: a write naming a stale `baseRevision` is rejected.
public struct CanvasDocument: Equatable, Sendable {
    /// No tombstones: an absent id was never created or was deleted.
    public private(set) var objects: [String: CanvasObject]

    public init(objects: [String: CanvasObject] = [:]) {
        self.objects = objects
    }

    public subscript(id: String) -> CanvasObject? { objects[id] }

    // MARK: - apply

    /// Applies one write after checking its base revision. This method assigns revisions: a create lands at 0, every
    /// later write at `existing.revision + 1`; the write's `author` is stamped, never the payload's.
    /// Create over an existing id is stale; update of a missing id upserts; delete of a missing id succeeds with
    /// `newRevision: -1`.
    public mutating func apply(_ write: CanvasWrite) -> ApplyResult {
        let existing = objects[write.id]

        switch write.op {
        case let .create(payload):
            if let existing {
                return .stale(current: existing)
            }
            return applyLanding(payload, author: write.author, id: write.id, newRevision: 0)

        case let .update(payload):
            guard let existing else {
                return applyLanding(payload, author: write.author, id: write.id, newRevision: 0)
            }
            guard write.baseRevision == existing.revision else {
                return .stale(current: existing)
            }
            if existing.kind == .island, existing.frame != payload.frame {
                Trace.line("island frame \(write.id) from=\(Self.rectText(existing.frame)) "
                           + "to=\(Self.rectText(payload.frame)) "
                           + "author=\(write.journalAuthor ?? write.author.rawValue) cause=\(write.origin)")
            }
            return applyLanding(payload, author: write.author, id: write.id, newRevision: existing.revision + 1)

        case let .delete(id):
            guard let existing else {
                return .applied(newRevision: -1)
            }
            guard write.baseRevision == existing.revision else {
                return .stale(current: existing)
            }
            objects.removeValue(forKey: id)
            return .applied(newRevision: existing.revision + 1)
        }
    }

    static func rectText(_ r: BoardRect) -> String {
        "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width))x\(Int(r.height))"
    }

    /// Stamps `newRevision` and `author` (never `.model` over `.user`) onto `payload` and stores it.
    private mutating func applyLanding(
        _ payload: CanvasObject, author: CanvasObject.Author, id: String, newRevision: Int
    ) -> ApplyResult {
        var object = payload
        object.revision = newRevision
        // A model write never takes an object away from the person, so a later reflow never treats it as the model's.
        let personOwned = objects[id]?.author == .user
        object.author = author == .model && personOwned ? .user : author
        objects[id] = object
        return .applied(newRevision: newRevision)
    }

    // MARK: - applyBatch

    /// All or nothing: one stale write discards the whole batch. Writes see each other in order.
    public mutating func applyBatch(_ writes: [CanvasWrite]) -> BatchResult {
        var scratch = self
        var applied: [ApplyResult] = []
        var staleCurrents: [CanvasObject] = []

        for write in writes {
            let result = scratch.apply(write)
            applied.append(result)
            if case let .stale(current) = result {
                staleCurrents.append(current)
            }
        }

        guard staleCurrents.isEmpty else {
            return .stale(staleCurrents)
        }

        self = scratch
        return .applied(applied)
    }
}

// MARK: - CanvasWrite

/// `baseRevision` may be `nil` only for `.create`; a `nil` on update/delete compares unequal and is rejected as stale.
public struct CanvasWrite: Equatable, Sendable {
    public enum Op: Equatable, Sendable {
        case create(CanvasObject)
        case update(CanvasObject)
        case delete(id: String)
    }

    public var op: Op
    public var baseRevision: Int?
    public var author: CanvasObject.Author
    /// A more specific journal author than `author` ("collaboration"); `nil` journals `author.rawValue`.
    public var journalAuthor: String?
    /// file:line, for the `island frame` trace. Not part of equality.
    public var origin: String

    public init(op: Op, baseRevision: Int?, author: CanvasObject.Author, journalAuthor: String? = nil,
                file: StaticString = #fileID, line: UInt = #line) {
        self.op = op
        self.baseRevision = baseRevision
        self.author = author
        self.journalAuthor = journalAuthor
        self.origin = "\(file):\(line)"
    }

    public static func == (lhs: CanvasWrite, rhs: CanvasWrite) -> Bool {
        lhs.op == rhs.op && lhs.baseRevision == rhs.baseRevision && lhs.author == rhs.author
            && lhs.journalAuthor == rhs.journalAuthor
    }

    /// Derived from `op`, so it cannot drift from the payload's id.
    public var id: String {
        switch op {
        case let .create(object): object.id
        case let .update(object): object.id
        case let .delete(id): id
        }
    }
}

// MARK: - ApplyResult / BatchResult

public enum ApplyResult: Equatable, Sendable {
    case applied(newRevision: Int)
    case stale(current: CanvasObject)
}

public enum BatchResult: Equatable, Sendable {
    case applied([ApplyResult])
    case stale([CanvasObject])
}

extension CanvasWrite {
    /// A viewport-only scene write: a view record, never an edit.
    public static let viewJournalAuthor = "view"

    /// Frames `BoardRefit` changes at open: housekeeping, never an edit.
    public static let refitJournalAuthor = "refit"

    public static func isEdit(journalAuthor: String) -> Bool {
        journalAuthor != viewJournalAuthor && journalAuthor != refitJournalAuthor
    }
}
