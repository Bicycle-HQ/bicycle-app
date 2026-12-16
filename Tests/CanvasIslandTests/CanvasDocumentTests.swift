import Foundation
import Testing
@testable import Base

// VOI-27 A2: `CanvasDocument` is the value-semantics collection of
// `CanvasObject` that optimistic concurrency is checked against. Two writers
// (the app and an agent-side tool, per `CanvasObject`'s own doc comment) can
// each hold a stale belief about an object's `revision`; `apply` is the ~40
// lines that catch that and hand the loser the truth instead of silently
// overwriting it.
//
// Edge-case semantics this file locks in (each picked deliberately, not by
// accident — see `CanvasDocument.swift` for the reasoning):
//   - create over an id that already exists           -> .stale(current:)
//   - update of an id that has never existed           -> upserts (applied)
//   - delete of an id that has never existed            -> idempotent no-op (applied, newRevision: -1)
//   - a delete whose baseRevision does not match        -> .stale(current:), object untouched
//   - first successful create                           -> revision 0
//   - every subsequent applied write on that object     -> existing.revision + 1

@Suite("CanvasDocument — optimistic concurrency")
struct CanvasDocumentTests {

    static func object(
        id: String, kind: CanvasObject.Kind = .node, revision: Int = 0,
        author: CanvasObject.Author = .user
    ) -> CanvasObject {
        CanvasObject(
            id: id, kind: kind, frame: BoardRect(x: 0, y: 0, width: 10, height: 10),
            revision: revision, author: author
        )
    }

    // MARK: - Stale write rejected, current handed back

    @Test("an update whose baseRevision does not match the stored revision is rejected, and the caller is handed the current object")
    func staleUpdateRejectedWithCurrentHandedBack() {
        var doc = CanvasDocument()
        let create = CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user)
        guard case .applied = doc.apply(create) else {
            Issue.record("expected create to apply"); return
        }

        // The stored object is at revision 0. Assume (wrongly) it is at 5.
        let stalePayload = Self.object(id: "n1", revision: 5, author: .model)
        let staleWrite = CanvasWrite(op: .update(stalePayload), baseRevision: 5, author: .model)
        let result = doc.apply(staleWrite)

        guard case let .stale(current) = result else {
            Issue.record("expected a stale rejection, got \(result)"); return
        }
        #expect(current.id == "n1")
        #expect(current.revision == 0)
        // Rejected — the store must be untouched.
        #expect(doc.objects["n1"]?.revision == 0)
    }

    // MARK: - Two non-conflicting concurrent-style writes both land

    @Test("two writes to different ids in the same batch both land, as if applied concurrently")
    func nonConflictingWritesBothLand() {
        var doc = CanvasDocument()
        let writeA = CanvasWrite(op: .create(Self.object(id: "a")), baseRevision: nil, author: .user)
        let writeB = CanvasWrite(op: .create(Self.object(id: "b")), baseRevision: nil, author: .model)

        let result = doc.applyBatch([writeA, writeB])

        guard case let .applied(results) = result else {
            Issue.record("expected both writes to apply, got \(result)"); return
        }
        #expect(results.count == 2)
        #expect(doc.objects["a"]?.revision == 0)
        #expect(doc.objects["b"]?.revision == 0)
        #expect(doc.objects["a"]?.author == .user)
        #expect(doc.objects["b"]?.author == .model)
    }

    // MARK: - Same-object second write with stale base rejected

    @Test("a second write against the same object using an already-superseded baseRevision is rejected")
    func sameObjectSecondWriteStaleBaseRejected() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user))

        // First update, grounded on the real current revision (0) -> lands, moves to 1.
        let firstUpdate = CanvasWrite(
            op: .update(Self.object(id: "n1", author: .user)), baseRevision: 0, author: .user
        )
        guard case .applied(let rev1) = doc.apply(firstUpdate), rev1 == 1 else {
            Issue.record("expected first update to land at revision 1"); return
        }

        // Second update still believes the object is at revision 0 (stale — a
        // concurrent writer already moved it to 1).
        let secondUpdate = CanvasWrite(
            op: .update(Self.object(id: "n1", author: .model)), baseRevision: 0, author: .model
        )
        let result = doc.apply(secondUpdate)

        guard case let .stale(current) = result else {
            Issue.record("expected stale rejection, got \(result)"); return
        }
        #expect(current.revision == 1)
        #expect(current.author == .user) // the winning write's author, untouched by the loser
    }

    // MARK: - Batch atomicity: one stale write poisons the whole batch

    @Test("if any write in a batch is stale, nothing in the batch lands")
    func batchAtomicityOneStalePoisonsAll() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user))
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n2")), baseRevision: nil, author: .user))

        // n1's write is valid (baseRevision 0 matches); n2's write assumes a
        // revision (5) that does not exist.
        let validWrite = CanvasWrite(
            op: .update(Self.object(id: "n1", author: .model)), baseRevision: 0, author: .model
        )
        let staleWrite = CanvasWrite(
            op: .update(Self.object(id: "n2", author: .model)), baseRevision: 5, author: .model
        )

        let result = doc.applyBatch([validWrite, staleWrite])

        guard case let .stale(currents) = result else {
            Issue.record("expected the batch to be rejected as stale, got \(result)"); return
        }
        #expect(currents.map(\.id) == ["n2"])

        // Neither write landed — not even the valid one.
        #expect(doc.objects["n1"]?.revision == 0)
        #expect(doc.objects["n1"]?.author == .user)
        #expect(doc.objects["n2"]?.revision == 0)
    }

    @Test("a batch where an earlier write's effect is what makes a later write in the same batch valid still lands entirely")
    func batchSequentialEffectsWithinTheBatch() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user))

        // Two updates to the SAME object in one batch: the second is only
        // valid because the first, applied first, already moved the
        // revision from 0 to 1.
        let first = CanvasWrite(op: .update(Self.object(id: "n1", author: .model)), baseRevision: 0, author: .model)
        let second = CanvasWrite(op: .update(Self.object(id: "n1", author: .user)), baseRevision: 1, author: .user)

        let result = doc.applyBatch([first, second])

        guard case .applied = result else {
            Issue.record("expected the batch to apply, got \(result)"); return
        }
        #expect(doc.objects["n1"]?.revision == 2)
        #expect(doc.objects["n1"]?.author == .user)
    }

    // MARK: - Delete-then-stale-write

    @Test("a delete whose baseRevision does not match the stored revision is rejected and the object is untouched")
    func deleteWithStaleBaseRejected() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user))
        _ = doc.apply(CanvasWrite(
            op: .update(Self.object(id: "n1")), baseRevision: 0, author: .user
        )) // now at revision 1

        let staleDelete = CanvasWrite(op: .delete(id: "n1"), baseRevision: 0, author: .model)
        let result = doc.apply(staleDelete)

        guard case let .stale(current) = result else {
            Issue.record("expected the delete to be rejected as stale, got \(result)"); return
        }
        #expect(current.revision == 1)
        #expect(doc.objects["n1"] != nil, "a rejected delete must not remove the object")
    }

    @Test("a delete whose baseRevision matches removes the object")
    func deleteWithMatchingBaseRemoves() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user))

        let result = doc.apply(CanvasWrite(op: .delete(id: "n1"), baseRevision: 0, author: .user))
        guard case .applied(let newRevision) = result else {
            Issue.record("expected the delete to apply, got \(result)"); return
        }
        #expect(newRevision == 1)
        #expect(doc.objects["n1"] == nil)
    }

    // MARK: - Revision monotonicity per object

    @Test("revision only ever increases for a given live object, across repeated applied writes")
    func revisionMonotonicityPerObject() {
        var doc = CanvasDocument()
        var revisions: [Int] = []

        guard case .applied(let r0) = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user)) else {
            Issue.record("expected create to apply"); return
        }
        revisions.append(r0)

        for i in 0..<3 {
            let write = CanvasWrite(op: .update(Self.object(id: "n1")), baseRevision: revisions.last!, author: .user)
            guard case .applied(let newRevision) = doc.apply(write) else {
                Issue.record("expected update \(i) to apply"); return
            }
            revisions.append(newRevision)
        }

        #expect(revisions == [0, 1, 2, 3])
        #expect(revisions == revisions.sorted())
    }

    // MARK: - Author stamping

    @Test("the author on the write is stamped onto the stored object, regardless of what the payload object itself claims")
    func authorStampingOverridesPayload() {
        var doc = CanvasDocument()
        // Payload claims .user; the write itself is authored by .model. The
        // write's author wins — it is the actual author of this mutation.
        let payload = Self.object(id: "n1", author: .user)
        let write = CanvasWrite(op: .create(payload), baseRevision: nil, author: .model)

        _ = doc.apply(write)

        #expect(doc.objects["n1"]?.author == .model)
    }

    @Test("author stamping holds across an update too, except that a model write never takes the person's object")
    func authorStampingOnUpdate() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1", author: .model)), baseRevision: nil, author: .model))
        let payload = Self.object(id: "n1", author: .model) // payload still claims .model
        _ = doc.apply(CanvasWrite(op: .update(payload), baseRevision: 0, author: .user))
        #expect(doc.objects["n1"]?.author == .user)

        // VOI-230: the model restyling, relabelling or re-packing the
        // person's object leaves it theirs.
        _ = doc.apply(CanvasWrite(op: .update(Self.object(id: "n1", author: .model)), baseRevision: 1, author: .model))
        #expect(doc.objects["n1"]?.author == .user)
        #expect(doc.objects["n1"]?.revision == 2)
    }

    // MARK: - Create over an existing id

    @Test("creating over an id that already exists is rejected as stale, regardless of the baseRevision supplied")
    func createOverExistingIDIsStale() {
        var doc = CanvasDocument()
        _ = doc.apply(CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .user))

        let secondCreate = CanvasWrite(op: .create(Self.object(id: "n1")), baseRevision: nil, author: .model)
        let result = doc.apply(secondCreate)

        guard case let .stale(current) = result else {
            Issue.record("expected create-over-existing to be rejected as stale, got \(result)"); return
        }
        #expect(current.id == "n1")
        #expect(current.revision == 0)
        #expect(doc.objects["n1"]?.author == .user, "the loser must not overwrite the original")
    }

    // MARK: - Update of a missing id

    @Test("updating an id that has never existed upserts it, using the write's payload and author")
    func updateOfMissingIDUpserts() {
        var doc = CanvasDocument()
        let payload = Self.object(id: "ghost", author: .user)
        let write = CanvasWrite(op: .update(payload), baseRevision: 0, author: .model)

        let result = doc.apply(write)

        guard case .applied(let newRevision) = result else {
            Issue.record("expected update-of-missing to upsert, got \(result)"); return
        }
        #expect(newRevision == 0)
        #expect(doc.objects["ghost"] != nil)
        #expect(doc.objects["ghost"]?.author == .model)
    }

    // MARK: - Delete of a missing id

    @Test("deleting an id that has never existed is an idempotent no-op, not an error")
    func deleteOfMissingIDIsNoop() {
        var doc = CanvasDocument()
        let result = doc.apply(CanvasWrite(op: .delete(id: "ghost"), baseRevision: nil, author: .user))

        guard case .applied(let newRevision) = result else {
            Issue.record("expected delete-of-missing to be a no-op success, got \(result)"); return
        }
        #expect(newRevision == -1)
        #expect(doc.objects["ghost"] == nil)
    }

    // MARK: - CanvasWrite.id derives from the op

    @Test("CanvasWrite.id matches the id of its underlying operation, for every op case")
    func writeIDDerivesFromOp() {
        let create = CanvasWrite(op: .create(Self.object(id: "c1")), baseRevision: nil, author: .user)
        let update = CanvasWrite(op: .update(Self.object(id: "u1")), baseRevision: 0, author: .user)
        let delete = CanvasWrite(op: .delete(id: "d1"), baseRevision: 0, author: .user)

        #expect(create.id == "c1")
        #expect(update.id == "u1")
        #expect(delete.id == "d1")
    }
}
