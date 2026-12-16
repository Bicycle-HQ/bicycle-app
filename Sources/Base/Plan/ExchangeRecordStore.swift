import Foundation

/// By island id: the exchange record compiled into an island, and the record its walk was written from.
public final class ExchangeRecordStore: @unchecked Sendable {
    public static let shared = ExchangeRecordStore()

    private let lock = Lock()
    private var records: [String: ExampleRecord] = [:]
    private var walked: [String: ExampleRecord] = [:]

    public init() {}

    public func set(_ record: ExampleRecord, island: String) {
        lock.withLock { records[island] = record }
    }

    public func record(island: String) -> ExampleRecord? {
        lock.withLock { records[island] }
    }

    public func setWalked(_ record: ExampleRecord, island: String) {
        lock.withLock { walked[island] = record }
    }

    /// `nil` when none was held for it.
    public func walkedRecord(island: String) -> ExampleRecord? {
        lock.withLock { walked[island] }
    }

    /// Returns how many exchange records went.
    @discardableResult
    public func forget(islands: Set<String>) -> Int {
        lock.withLock {
            let before = records.count
            records = records.filter { !islands.contains($0.key) }
            walked = walked.filter { !islands.contains($0.key) }
            return before - records.count
        }
    }
}
