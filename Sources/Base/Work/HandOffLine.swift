import Foundation
import Synchronization

/// One hand-off line per dispatch, said by the voice or the dispatcher, never both or neither.
/// The reply processor marks `voiceOwns`; a held dispatch calls `release` and the dispatcher owns the line again.
public enum HandOffLine {
    /// Seconds; older entries are dropped.
    static let keep: TimeInterval = 600

    private static let store = Mutex([UUID: Date]())

    /// Called before the turn's dispatch is sent.
    public static func voiceOwns(_ op: UUID) {
        let now = Date()
        store.withLock { entries in
            entries = entries.filter { now.timeIntervalSince($0.value) < keep }
            entries[op] = now
        }
    }

    public static func isVoiceOwned(_ op: UUID) -> Bool {
        store.withLock { $0[op] != nil }
    }

    /// The dispatch did not go out on its own, so the line is the dispatcher's. Returns whether the voice owned it.
    @discardableResult
    public static func release(_ op: UUID) -> Bool {
        let owned = store.withLock { $0.removeValue(forKey: op) != nil }
        let onStart = afterStart.withLock { $0.removeValue(forKey: op) != nil }
        return owned || onStart
    }

    // MARK: Said once the lookup has started

    /// Turns whose reply said nothing about the dispatch; the voice words the hand-off once the lookup starts.
    private static let afterStart = Mutex([UUID: Date]())

    /// No filler stands in for the line. Called before the turn's dispatch is sent.
    public static func voiceSaysOnStart(_ op: UUID) {
        let now = Date()
        afterStart.withLock { entries in
            entries = entries.filter { now.timeIntervalSince($0.value) < keep }
            entries[op] = now
        }
    }

    /// Not consumed on read, so every dispatch of the turn joins one line (`release` or age drops it).
    public static func saysOnStart(_ op: UUID) -> Bool {
        afterStart.withLock { $0[op] != nil }
    }

    /// From each brief's subject; names no harness, model or effort. Used when the voice cannot word the line in time.
    public static func neutralLine(briefs: [String]) -> String {
        let subjects = briefs.map(subject(of:)).filter { !$0.isEmpty }
        guard !subjects.isEmpty else { return "Started on that in the background." }
        return "Started on " + subjects.joined(separator: ", and ") + "."
    }

    /// First sentence, at most 12 words, lower-case first letter, no closing punctuation.
    static func subject(of brief: String) -> String {
        let flat = brief.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let first = flat.split(whereSeparator: { ".?!".contains($0) }).first.map(String.init) ?? flat
        let words = first.split(separator: " ").prefix(12).joined(separator: " ")
        guard let head = words.first else { return "" }
        return head.lowercased() + words.dropFirst()
    }

    // MARK: Whether a dispatch asks first

    private static let asksFirstCheck = Mutex<@Sendable () -> Bool>({ false })

    /// Set by the app; read on the voice path, which has no settings of its own.
    public static func setDispatchAsksFirst(_ check: @escaping @Sendable () -> Bool) {
        asksFirstCheck.withLock { $0 = check }
    }

    public static func dispatchAsksFirst() -> Bool {
        let check = asksFirstCheck.withLock { $0 }
        return check()
    }

    // MARK: The receipt of a refine

    private static let receipts = Mutex([UUID: Date]())

    /// Called after the reply's text is in (non-empty) and before the refine is sent.
    public static func voiceSaidReceipt(_ op: UUID) {
        let now = Date()
        receipts.withLock { entries in
            entries = entries.filter { now.timeIntervalSince($0.value) < keep }
            entries[op] = now
        }
    }

    /// If so, Canvas says no task-event line for it.
    public static func receiptSaidByVoice(_ op: UUID?) -> Bool {
        guard let op else { return false }
        return receipts.withLock { $0[op] != nil }
    }
}
