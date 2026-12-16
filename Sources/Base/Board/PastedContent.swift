import Foundation
import Synchronization

/// A pasted link's content, read once at paste time so a turn carries the page, not only its address.
public enum PastedContent: Sendable, Equatable {
    case reading
    /// `via`: where it was read from ("GitHub", "the page in the Preview island").
    case read(title: String, text: String, via: String)
    case unreadable(String)

    public var traceName: String {
        switch self {
        case .reading: "reading"
        case .read: "read"
        case .unreadable: "unreadable"
        }
    }

    /// For a link the document reader read whole: the text is pass 1, and the source is saved for the deep run.
    public static func documentVia(characters: Int) -> String {
        "Bicycle's document reader, which read the whole source (\(characters) characters); below are its title,"
            + " authors and pass 1 (abstract, introduction, headings, conclusion)"
    }

    /// A document's whole pass 1, else `limit`.
    public func factLimit(_ limit: Int) -> Int {
        if case let .read(_, _, via) = self, via.hasPrefix("Bicycle's document reader") {
            return max(limit, DocumentSource.passOneLimit + 200)
        }
        return limit
    }

    public var unreadableReason: String? {
        if case let .unreadable(reason) = self { return reason }
        return nil
    }

    public var characters: Int {
        if case let .read(_, text, _) = self { return text.count }
        return 0
    }

    /// Clipped to `limit`. A link still being read or unreadable says so, so the model does not guess.
    public func promptText(limit: Int) -> String {
        switch self {
        case .reading:
            return "Content: still being read; what it says is not available yet."
        case let .read(title, text, via):
            let heading = title.isEmpty ? "Content (read from \(via)):" : "Content (read from \(via)), titled \"\(title)\":"
            return heading + "\n" + Self.clipped(text, to: limit)
        case let .unreadable(reason):
            return "Content: could not read: \(reason). Do not guess what it says."
        }
    }

    /// At most `limit` characters, marker included.
    public static func clipped(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let marker = "… (clipped, \(text.count) characters total)"
        return String(text.prefix(max(0, limit - marker.count))) + marker
    }
}

/// Every pasted link's content this run, by the paste's island id. Read text beats a failure, host beats page.
public final class PastedContentStore: Sendable {
    public static let shared = PastedContentStore()

    public enum Reader: String, Sendable {
        case host
        case page
    }

    private enum Slot: Sendable {
        case pending(since: Date)
        case done(PastedContent)
    }

    private struct Entry: Sendable {
        var host: Slot?
        var page: Slot?
    }

    private let entries = Mutex<[String: Entry]>([:])

    public init() {}

    /// A reader that already answered is not reset.
    public func expect(_ reader: Reader, islandID: String, now: Date = Date()) {
        entries.withLock { entries in
            var entry = entries[islandID] ?? Entry()
            switch reader {
            case .host where entry.host == nil: entry.host = .pending(since: now)
            case .page where entry.page == nil: entry.page = .pending(since: now)
            default: break
            }
            entries[islandID] = entry
        }
    }

    /// Ignored for an island no paste owns. A read page is never replaced by a later failure or an empty page.
    @discardableResult
    public func finish(_ reader: Reader, islandID: String, _ content: PastedContent) -> Bool {
        entries.withLock { (entries: inout [String: Entry]) -> Bool in
            guard var entry = entries[islandID] else { return false }
            switch reader {
            case .host:
                entry.host = .done(content)
            case .page:
                if case .done(.read) = entry.page, case .unreadable = content { return false }
                entry.page = .done(content)
            }
            entries[islandID] = entry
            return true
        }
    }

    /// Clear Board. Returns how many were forgotten.
    @discardableResult
    public func forget(islands: Set<String>) -> Int {
        entries.withLock { entries in
            let before = entries.count
            entries = entries.filter { !islands.contains($0.key) }
            return before - entries.count
        }
    }

    /// `nil` when no reader was started.
    public func content(islandID: String) -> PastedContent? {
        entries.withLock { entries in entries[islandID].flatMap(Self.combined) }
    }

    private static func combined(_ entry: Entry) -> PastedContent? {
        if case let .done(content) = entry.host, case .read = content { return content }
        if case let .done(content) = entry.page, case .read = content { return content }
        if case .pending = entry.host { return .reading }
        if case .pending = entry.page { return .reading }
        if case let .done(content) = entry.host { return content }
        if case let .done(content) = entry.page { return content }
        return nil
    }

    /// Waits up to `limit` for reads started in the last `recent` seconds, so a question right after a paste carries its content.
    public func waitForRecentReads(atMost limit: Duration, recent: TimeInterval = 30) async
        -> (waited: Duration, pending: Int) {
        let started = ContinuousClock.now
        while true {
            let pending = pendingCount(recent: recent)
            let waited = ContinuousClock.now - started
            if pending == 0 || waited >= limit { return (waited, pending) }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func pendingCount(recent: TimeInterval, now: Date = Date()) -> Int {
        entries.withLock { entries in
            entries.values.reduce(0) { count, entry in
                guard case .reading = Self.combined(entry) else { return count }
                let since = [entry.host, entry.page].compactMap { slot -> Date? in
                    if case let .pending(since) = slot { return since }
                    return nil
                }.max()
                guard let since, now.timeIntervalSince(since) <= recent else { return count }
                return count + 1
            }
        }
    }
}

// The board's read document rides as a pasted link whenever no paste in the turn carries it.
extension PastedItem {
    /// Adds the board's document first when no paste carries it; returns it when added. The paste tray is unchanged.
    public static func withBoardDocument(_ pastes: [PastedItem], board: UUID,
                                         documents: DocumentSourceStore = .shared,
                                         contents: PastedContentStore = .shared)
        -> (items: [PastedItem], added: DocumentSource?) {
        guard let document = documents.document(board: board), !document.reading,
              !document.passOne.isEmpty,
              !pastes.contains(where: { $0.carries(document: document.ref) }) else { return (pastes, nil) }
        let item = PastedItem(kind: .link, text: document.ref, pastedAt: .distantPast, id: board)
        contents.expect(.host, islandID: item.islandID)
        contents.finish(.host, islandID: item.islandID,
                        .read(title: document.title ?? "", text: document.passOne,
                              via: PastedContent.documentVia(characters: document.characters)))
        return ([item] + pastes, document)
    }

    /// A link to it, or a text paste naming it (what a pasted PDF leaves in the tray).
    public func carries(document ref: String) -> Bool {
        switch kind {
        case .link: return text == ref
        case .text: return text.contains(ref)
        case .image: return false
        }
    }
}
