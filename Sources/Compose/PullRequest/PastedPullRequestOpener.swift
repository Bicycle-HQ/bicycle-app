import Base
import Foundation
import KnowledgeBase

/// After a PR paste, if the person stays quiet, the voice model opens and offers to dive in.
/// The wait counts only while the mic is on and nobody speaks. Speaking first does not drop the opening; it is offered once the reply ends.
@MainActor
public final class PastedPullRequestOpener {
    struct Pending {
        var pr: PullRequestRef
        var board: UUID
        var pastedAt: Date
        var quietSince: Date?
        var spoke = false
        var islandAtPaste: String?
    }

    static let pollInterval: Duration = .milliseconds(200)

    private var pending: Pending? {
        didSet {
            if let old = oldValue, old.pr != pending?.pr || old.board != pending?.board {
                PullRequestMaterialStore.shared.setOpeningPending(false, pr: old.pr, board: old.board)
            }
            if let pending { PullRequestMaterialStore.shared.setOpeningPending(true, pr: pending.pr, board: pending.board) }
        }
    }
    private var poller: Task<Void, Never>?
    private let live: @MainActor () -> Bool
    private let talking: @MainActor () -> Bool
    private let boardOnScreen: @MainActor () -> UUID?
    private let wait: @MainActor () -> TimeInterval
    private let skillIsland: @MainActor (UUID) -> String?
    private let offer: @MainActor (PullRequestRef, UUID) -> Void

    /// A new skill island after the paste means the opening was given.
    public init(live: @escaping @MainActor () -> Bool, talking: @escaping @MainActor () -> Bool,
         boardOnScreen: @escaping @MainActor () -> UUID?, wait: @escaping @MainActor () -> TimeInterval,
         skillIsland: @escaping @MainActor (UUID) -> String?,
         offer: @escaping @MainActor (PullRequestRef, UUID) -> Void) {
        self.live = live
        self.talking = talking
        self.boardOnScreen = boardOnScreen
        self.wait = wait
        self.skillIsland = skillIsland
        self.offer = offer
    }

    /// A newer paste replaces one that waits.
    public func pasted(_ pr: PullRequestRef, board: UUID, now: Date = Date()) {
        let micOn = live()
        pending = Pending(pr: pr, board: board, pastedAt: now, quietSince: micOn && !talking() ? now : nil,
                          islandAtPaste: skillIsland(board))
        Trace.line("paste opening: waiting pr=\(pr.shortName) mic=\(micOn ? "on" : "off") "
                   + "wait_s=\(wait()) board=\(board.uuidString.prefix(8))")
        startPolling()
    }

    private func startPolling() {
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                if !self.poll(now: Date()) { break }
            }
            self?.poller = nil
        }
    }

    /// Returns whether a paste still waits.
    public func poll(now: Date) -> Bool {
        guard var entry = pending else { return false }
        if let onScreen = boardOnScreen(), onScreen != entry.board {
            Trace.line("paste opening: dropped pr=\(entry.pr.shortName) reason=another board on screen")
            pending = nil
            return false
        }
        if let island = skillIsland(entry.board), island != entry.islandAtPaste {
            Trace.line("paste opening: given pr=\(entry.pr.shortName) reason=a turn started the skill's explanation")
            pending = nil
            return false
        }
        guard live() else {
            if entry.quietSince != nil {
                entry.quietSince = nil
                pending = entry
            }
            return true
        }
        if talking() {
            if entry.quietSince != nil || now.timeIntervalSince(entry.pastedAt) > 0.5 {
                if !entry.spoke {
                    Trace.line("paste opening: kept pr=\(entry.pr.shortName) reason=the person spoke first")
                }
                entry.spoke = true
                entry.quietSince = nil
                pending = entry
            }
            return true
        }
        guard let quietSince = entry.quietSince else {
            entry.quietSince = now
            pending = entry
            Trace.line("paste opening: mic on, wait starts pr=\(entry.pr.shortName) after_turn=\(entry.spoke)")
            return true
        }
        guard now.timeIntervalSince(quietSince) >= wait() else { return true }
        pending = nil
        Trace.line("paste opening: offer pr=\(entry.pr.shortName) quiet_s=\(Int(now.timeIntervalSince(quietSince)))"
                   + " after_turn=\(entry.spoke)")
        offer(entry.pr, entry.board)
        return false
    }
}
