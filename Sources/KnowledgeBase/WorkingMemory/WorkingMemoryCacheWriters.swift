import Base
import Foundation

/// Writes cache entries between memory-manager runs (which take tens of seconds): one checked file write, no model, own entries only.
public protocol WorkingMemoryCacheWriting: Sendable {
    func upsert(boardID: UUID, id: String, text: String, source: String)
    /// `nil` kind falls back to `CacheEntry.Kind.of`.
    func upsert(boardID: UUID, id: String, text: String, source: String, kind: WorkingMemory.CacheEntry.Kind?)
    /// A missing id is not an error.
    func remove(boardID: UUID, id: String)
}

extension WorkingMemoryCacheWriting {
    public func upsert(boardID: UUID, id: String, text: String, source: String,
                       kind: WorkingMemory.CacheEntry.Kind?) {
        upsert(boardID: boardID, id: id, text: text, source: source)
    }
}

/// Callers are on the main actor, so writes go to one serial utility queue; a version conflict is retried once.
public final class WorkingMemoryCacheWriter: WorkingMemoryCacheWriting, @unchecked Sendable {

    private let store: any WorkingMemoryStore
    #if !os(WASI)
    private let queue: DispatchQueue
    #endif
    private let trace: @Sendable (String) -> Void
    private let clock: @Sendable () -> Date

    #if os(WASI)
    /// WASI has no Dispatch: each write runs in its own task, serially because a write never suspends.
    public init(
        store: any WorkingMemoryStore,
        clock: @escaping @Sendable () -> Date = Date.init,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        self.store = store
        self.clock = clock
        self.trace = trace
    }
    #else
    public init(
        store: any WorkingMemoryStore,
        queue: DispatchQueue = DispatchQueue(label: "canvas.working-memory.cache", qos: .utility),
        clock: @escaping @Sendable () -> Date = Date.init,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        self.store = store
        self.queue = queue
        self.clock = clock
        self.trace = trace
    }
    #endif

    public func upsert(boardID: UUID, id: String, text: String, source: String) {
        upsert(boardID: boardID, id: id, text: text, source: source, kind: nil)
    }

    public func upsert(boardID: UUID, id: String, text: String, source: String,
                       kind: WorkingMemory.CacheEntry.Kind?) {
        let entry = WorkingMemory.CacheEntry(id: id, text: text, source: source, writtenAt: clock(), kind: kind)
        apply(boardID: boardID, what: "upsert \(id)") { [store] version in
            try store.updateCache(boardID: boardID, upserts: [entry], removals: [], expectedVersion: version)
        }
    }

    public func remove(boardID: UUID, id: String) {
        apply(boardID: boardID, what: "remove \(id)") { [store] version in
            try store.updateCache(boardID: boardID, upserts: [], removals: [id], expectedVersion: version)
        }
    }

    /// A second conflict is traced and dropped: the entry is a convenience, not worth holding the queue.
    private func apply(boardID: UUID, what: String,
                       _ write: @escaping @Sendable (Int) throws -> WorkingMemory) {
        let trace = self.trace
        let store = self.store
        let run: @Sendable () -> Void = {
            for attempt in 0..<2 {
                do {
                    let version = (try store.load(boardID: boardID))?.version ?? 0
                    _ = try write(version)
                    return
                } catch WorkingMemoryStoreError.staleVersion where attempt == 0 {
                    continue
                } catch {
                    trace("working memory cache write failed board=\(boardID.uuidString.prefix(8))"
                          + " \(what): \(error.localizedDescription)")
                    return
                }
            }
            trace("working memory cache write failed board=\(boardID.uuidString.prefix(8))"
                  + " \(what): the version moved twice")
        }
        #if os(WASI)
        Task { run() }
        #else
        queue.async(execute: run)
        #endif
    }
}

/// One entry per lookup run, replaced on answer. A completed entry keeps request, answer and findings for follow-ups.
public enum DispatchMemoryEntry {

    public static let source = "dispatch"

    public static func id(runID: UUID) -> String {
        "inflight-\(runID.uuidString.lowercased())"
    }

    /// The sent brief is cut at `inFlightPartLimit`; the step is only its verb, never a command or tool arguments.
    public static func inFlight(brief: String, sentAt: Date, runID: UUID,
                                sentBrief: String? = nil, latestStep: String? = nil) -> String {
        var line = "In flight: \(oneLine(brief)) — sent \(time(sentAt)), run \(runID.uuidString.lowercased())"
        if let sentBrief = sentBrief.map(oneLine), !sentBrief.isEmpty, sentBrief != oneLine(brief) {
            line += " — brief sent to the agent: \(cut(sentBrief, to: inFlightPartLimit))"
        }
        if let step = latestStep.flatMap(stepName) {
            line += " — latest step: \(step)"
        }
        return line
    }

    /// Characters.
    public static let inFlightPartLimit = 200

    /// First word, letters only ("Running: git log" is "Running").
    static func stepName(_ activity: String) -> String? {
        let first = oneLine(activity).split(whereSeparator: { !$0.isLetter }).first.map(String.init)
        guard let first, !first.isEmpty else { return nil }
        return cut(first, to: inFlightPartLimit)
    }

    static func cut(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    /// The first claim is the sentence a person is most likely to ask about next.
    public static func answered(spoken: String, claim: String?) -> String {
        let claim = claim.map(oneLine).flatMap { $0.isEmpty ? nil : $0 }
        return "Answered: \(oneLine(spoken))" + (claim.map { " — \($0)" } ?? "")
    }

    public static func durableBrief(request: String, answer: LookupAnswer) -> String {
        var lines = [
            "# DURABLE RESEARCH BRIEF",
            "## Requested outcome",
            oneLine(request),
            "## Answer",
            oneLine(answer.spoken),
            "## Findings",
        ]

        let findings = answer.units.compactMap(finding).prefix(12)
        if findings.isEmpty {
            lines.append("- The background agent returned no separately structured findings.")
        } else {
            lines.append(contentsOf: findings.map { "- \($0)" })
        }

        lines += [
            "## Useful continuations",
            "- Explain, verify, compare, or implement any finding above.",
            "- Continue this topic through the board's existing background-agent session; do not start duplicate research.",
        ]
        return lines.joined(separator: "\n")
    }

    public static func firstClaim(in units: [LookupUnit]) -> String? {
        guard let claim = units.first(where: { $0.kind == .claim }) else { return nil }
        let title = claim.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let body = claim.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    private static func finding(_ unit: LookupUnit) -> String? {
        let title = oneLine(unit.title)
        let body = oneLine(unit.body)
        let content: String
        switch (title.isEmpty, body.isEmpty) {
        case (false, false): content = "\(title) — \(body)"
        case (false, true): content = title
        case (true, false): content = body
        case (true, true): return nil
        }
        let citations = unit.evidence.map(oneLine).filter { !$0.isEmpty }
        let cited = citations.isEmpty ? "" : " [code: \(citations.joined(separator: ", "))]"
        return "[\(unit.kind.rawValue)] \(content)\(cited)"
    }

    static func time(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }

    static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One entry per landed island, so the voice agent knows what is already on the board.
public enum PainterMemoryEntry {

    public static let source = "painter"

    public static func id(islandID: String) -> String { "island-\(islandID)" }

    public static func text(title: String, claim: String?, units: [LookupUnit]) -> String {
        // Worded as a title so the voice never repeats it as a fact.
        var lines = ["Island on the board, titled \u{201C}\(DispatchMemoryEntry.oneLine(title))\u{201D}"]
        if let claim = claim.map(DispatchMemoryEntry.oneLine), !claim.isEmpty {
            lines.append(claim)
        }
        var seen: Set<LookupUnit.Kind> = []
        for unit in units where seen.insert(unit.kind).inserted {
            let title = DispatchMemoryEntry.oneLine(unit.title)
            lines.append("- \(unit.kind.rawValue)" + (title.isEmpty ? "" : ": \(title)"))
        }
        return lines.joined(separator: "\n")
    }
}
