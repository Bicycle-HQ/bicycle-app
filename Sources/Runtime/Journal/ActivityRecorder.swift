import Base
import Foundation

/// Writes run off the main actor on a serial queue; reads stay synchronous because they take microseconds.
public final class ActivityRecorder: ActivityRecording, @unchecked Sendable {
    private let ledger: any BoardActivityLedger
    private let queue = DispatchQueue(label: "com.canvas.activity", qos: .utility)
    private let lock = NSLock()
    private var failures = 0
    /// Reported once per launch, not per row.
    private var reportedFailure = false
    public var onError: (@Sendable (String) -> Void)?

    public init(ledger: any BoardActivityLedger) {
        self.ledger = ledger
    }

    public func record(_ appends: [ActivityAppend]) {
        guard !appends.isEmpty else { return }
        let ledger = self.ledger
        queue.async { [weak self] in
            do {
                try ledger.record(appends)
            } catch {
                self?.noteFailure(error)
            }
        }
    }

    private func noteFailure(_ error: Error) {
        lock.lock()
        failures += 1
        let first = !reportedFailure
        reportedFailure = true
        lock.unlock()
        if first { onError?("board activity not recorded: \(error.localizedDescription)") }
    }

    public var failureCount: Int {
        lock.lock(); defer { lock.unlock() }
        return failures
    }

    /// Test support only: production code must never wait on this queue.
    public func drain() {
        queue.sync {}
    }

    public func runs(boardID: UUID) -> [ActivityRun] {
        (try? ledger.runs(boardID: boardID)) ?? []
    }

    public func events(runID: UUID) -> [ActivityRecord] {
        (try? ledger.events(runID: runID)) ?? []
    }

    /// Runs on the write queue so batches already handed to `record` land before the purge.
    public func purge(boardID: UUID) throws {
        try queue.sync { try ledger.purge(boardID: boardID) }
    }
}
