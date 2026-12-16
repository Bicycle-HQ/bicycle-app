import Base
import Runtime
import KnowledgeBase
import Foundation

/// In memory only. Written on the main actor, read from anywhere.
public final class ReportStore: @unchecked Sendable {
    /// `typed`: the run came from the typed lane, so its lines go to a transcript, never to the voice.
    public struct Held: Sendable, Equatable {
        public var report: Decide.Report
        public var typed: Bool

        public init(report: Decide.Report, typed: Bool) {
            self.report = report
            self.typed = typed
        }
    }

    public static let defaultCap = 20

    private let lock = NSLock()
    private let cap: Int
    private var byBoard: [UUID: [Decide.Report]] = [:]
    private var held: [UUID: Held] = [:]

    public init(cap: Int = ReportStore.defaultCap) {
        self.cap = max(1, cap)
    }

    public func record(_ report: Decide.Report, board: UUID) {
        lock.withLock {
            var list = byBoard[board] ?? []
            list.insert(report, at: 0)
            if list.count > cap { list.removeLast(list.count - cap) }
            byBoard[board] = list
        }
    }

    @discardableResult
    public func forget(board: UUID) -> Int {
        lock.withLock { byBoard.removeValue(forKey: board)?.count ?? 0 }
    }

    public func reports(board: UUID) -> [Decide.Report] {
        lock.withLock { byBoard[board] ?? [] }
    }

    public func latest(board: UUID) -> Decide.Report? {
        reports(board: board).first
    }

    public func hold(_ report: Decide.Report, forJob job: UUID, typed: Bool) {
        lock.withLock { held[job] = Held(report: report, typed: typed) }
    }

    public func takeHeld(job: UUID) -> Held? {
        lock.withLock { held.removeValue(forKey: job) }
    }
}
