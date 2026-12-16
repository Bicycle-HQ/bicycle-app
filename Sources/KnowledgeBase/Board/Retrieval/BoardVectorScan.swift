#if canImport(Accelerate)
import Accelerate
#endif
import Foundation

public enum BoardVectorMath {
    /// `nil` for a zero or non-finite vector.
    public static func normalized(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        var sumOfSquares: Float = 0
        #if canImport(Accelerate)
        vDSP_svesq(vector, 1, &sumOfSquares, vDSP_Length(vector.count))
        #else
        for value in vector { sumOfSquares += value * value }
        #endif
        let norm = sumOfSquares.squareRoot()
        guard norm.isFinite, norm > 0 else { return nil }
        var scale = 1 / norm
        #if canImport(Accelerate)
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &out, 1, vDSP_Length(vector.count))
        return out
        #else
        return vector.map { $0 * scale }
        #endif
    }

    /// Brute force: for hundreds to low thousands of unit-length rows this is well under a millisecond.
    public static func nearest(_ query: [Float], in matrix: BoardVectorMatrix, k: Int,
                               minimum: Float = -1) -> [(id: Int64, similarity: Float)] {
        let rows = matrix.ids.count
        guard k > 0, rows > 0, matrix.dimension == query.count,
              matrix.values.count == rows * matrix.dimension else { return [] }
        var scores = [Float](repeating: 0, count: rows)
        #if canImport(Accelerate)
        vDSP_mmul(matrix.values, 1, query, 1, &scores, 1,
                  vDSP_Length(rows), 1, vDSP_Length(matrix.dimension))
        #else
        // Without Accelerate (WASI): one dot per row.
        let dimension = matrix.dimension
        matrix.values.withUnsafeBufferPointer { values in
            for row in 0..<rows {
                var dot: Float = 0
                let base = row * dimension
                for column in 0..<dimension { dot += values[base + column] * query[column] }
                scores[row] = dot
            }
        }
        #endif
        // A bounded min-heap instead of sorting every row (12–16 ms); same order: similarity desc, then id asc.
        var heap = TopK(capacity: min(k, rows))
        for (row, score) in scores.enumerated() where score >= minimum {
            heap.offer((matrix.ids[row], score))
        }
        return heap.sorted()
    }

    @inline(__always)
    static func ranksBefore(_ a: (id: Int64, similarity: Float), _ b: (id: Int64, similarity: Float)) -> Bool {
        a.similarity != b.similarity ? a.similarity > b.similarity : a.id < b.id
    }

    /// The root is the worst kept entry; a new row replaces it only when it ranks before the root.
    struct TopK {
        private let capacity: Int
        private var items: [(id: Int64, similarity: Float)] = []

        init(capacity: Int) {
            self.capacity = max(0, capacity)
            items.reserveCapacity(self.capacity)
        }

        mutating func offer(_ item: (id: Int64, similarity: Float)) {
            guard capacity > 0 else { return }
            if items.count < capacity {
                items.append(item)
                siftUp(items.count - 1)
            } else if BoardVectorMath.ranksBefore(item, items[0]) {
                items[0] = item
                siftDown(0)
            }
        }

        func sorted() -> [(id: Int64, similarity: Float)] {
            items.sorted(by: BoardVectorMath.ranksBefore)
        }

        private mutating func siftUp(_ start: Int) {
            var child = start
            while child > 0 {
                let parent = (child - 1) / 2
                guard BoardVectorMath.ranksBefore(items[parent], items[child]) else { return }
                items.swapAt(parent, child)
                child = parent
            }
        }

        private mutating func siftDown(_ start: Int) {
            var parent = start
            while true {
                let left = 2 * parent + 1
                let right = left + 1
                var worst = parent
                if left < items.count, BoardVectorMath.ranksBefore(items[worst], items[left]) { worst = left }
                if right < items.count, BoardVectorMath.ranksBefore(items[worst], items[right]) { worst = right }
                guard worst != parent else { return }
                items.swapAt(parent, worst)
                parent = worst
            }
        }
    }
}

/// Loaded once and kept current in place by the indexer; never dropped for a write. Changes racing
/// a load are applied to it, keyed by chunk id.
public final class BoardVectorCache: @unchecked Sendable {
    private struct Resident {
        var revision: String
        var dimension: Int
        var ids: [Int64]
        var values: [Float]
        var row: [Int64: Int]

        init(revision: String, matrix: BoardVectorMatrix) {
            self.revision = revision
            dimension = matrix.dimension
            ids = matrix.ids
            values = matrix.values
            row = Dictionary(matrix.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }

        var matrix: BoardVectorMatrix { BoardVectorMatrix(ids: ids, dimension: dimension, values: values) }

        mutating func upsert(_ rows: [(id: Int64, vector: [Float])]) {
            for (id, vector) in rows {
                if dimension == 0, !vector.isEmpty { dimension = vector.count }
                guard vector.count == dimension else { continue }
                if let index = row[id] {
                    values.replaceSubrange((index * dimension)..<((index + 1) * dimension), with: vector)
                } else {
                    row[id] = ids.count
                    ids.append(id)
                    values.append(contentsOf: vector)
                }
            }
        }

        /// Swap-remove: the last row moves into the removed row's place.
        mutating func remove(_ removed: [Int64]) {
            for id in removed {
                guard let index = row.removeValue(forKey: id) else { continue }
                let last = ids.count - 1
                if index != last {
                    let lastID = ids[last]
                    ids[index] = lastID
                    row[lastID] = index
                    values.replaceSubrange((index * dimension)..<((index + 1) * dimension),
                                           with: values[(last * dimension)..<((last + 1) * dimension)])
                }
                ids.removeLast()
                values.removeLast(dimension)
            }
        }
    }

    private enum Change {
        case upsert(revision: String, rows: [(id: Int64, vector: [Float])])
        case remove([Int64])
    }

    private let lock = NSLock()
    private var residents: [UUID: Resident] = [:]
    private var pending: [UUID: [Change]] = [:]
    private var loadsInFlight: [UUID: Int] = [:]
    private var generations: [UUID: Int] = [:]

    public init() {}

    /// A resident set of another revision is replaced.
    public func matrix(boardID: UUID, revision: String,
                       load: () throws -> BoardVectorMatrix) rethrows -> BoardVectorMatrix {
        lock.lock()
        if let resident = residents[boardID], resident.revision == revision {
            lock.unlock()
            return resident.matrix
        }
        let generation = generations[boardID, default: 0]
        loadsInFlight[boardID, default: 0] += 1
        if pending[boardID] == nil { pending[boardID] = [] }
        lock.unlock()

        let loaded: BoardVectorMatrix
        do {
            loaded = try load()
        } catch {
            lock.lock(); finishLoad(boardID); lock.unlock()
            throw error
        }

        lock.lock()
        defer { lock.unlock() }
        let changes = pending[boardID] ?? []
        finishLoad(boardID)
        guard generations[boardID, default: 0] == generation else { return loaded }
        if let resident = residents[boardID], resident.revision == revision {
            // Another load finished first and has been kept current since.
            return resident.matrix
        }
        var resident = Resident(revision: revision, matrix: loaded)
        for change in changes {
            switch change {
            case let .upsert(changeRevision, rows) where changeRevision == revision: resident.upsert(rows)
            case let .remove(ids): resident.remove(ids)
            default: break
            }
        }
        residents[boardID] = resident
        return resident.matrix
    }

    private func finishLoad(_ boardID: UUID) {
        let remaining = loadsInFlight[boardID, default: 1] - 1
        if remaining <= 0 {
            loadsInFlight[boardID] = nil
            pending[boardID] = nil
        } else {
            loadsInFlight[boardID] = remaining
        }
    }

    public func preload(boardID: UUID, revision: String, load: () throws -> BoardVectorMatrix) rethrows {
        _ = try matrix(boardID: boardID, revision: revision, load: load)
    }

    /// Rows of another revision or length are ignored.
    public func upsert(boardID: UUID, revision: String, rows: [(id: Int64, vector: [Float])]) {
        guard !rows.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        if residents[boardID]?.revision == revision { residents[boardID]?.upsert(rows) }
        pending[boardID]?.append(.upsert(revision: revision, rows: rows))
    }

    public func remove(boardID: UUID, ids: [Int64]) {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        residents[boardID]?.remove(ids)
        pending[boardID]?.append(.remove(ids))
    }

    public func isResident(boardID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return residents[boardID] != nil
    }

    public func release(boardID: UUID) {
        invalidate(boardID: boardID)
    }

    public func invalidate(boardID: UUID) {
        lock.lock()
        residents[boardID] = nil
        generations[boardID, default: 0] += 1
        lock.unlock()
    }
}
