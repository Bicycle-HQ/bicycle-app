import Foundation
import Base
import RuntimeCore

/// A drawing period runs from the first whiteboard edit until `wait` seconds after the last edit or
/// speech; Canvas then replies once about the final state. No clock of its own: the caller records
/// events and polls.
public struct EditResponseGate: Sendable {
    /// Unless the person set another (Settings, Conversation).
    public static let defaultWait: TimeInterval = 10
    /// The range the setting is kept within.
    public static let waitRange: ClosedRange<TimeInterval> = 2...60

    /// Meaning-changing edits (most meaningful first), the batch in words, and what was said while drawing.
    public struct Response: Sendable, Equatable {
        public var edits: [Decide.BoardEdit]
        public var primary: Decide.BoardEdit { edits[0] }
        /// "The person added an arrow from A to F on the whiteboard."
        public var words: String
        /// The person's words during the period that got no reply, oldest
        /// first.
        public var heard: [String]

        public init(edits: [Decide.BoardEdit], heard: [String] = []) {
            self.edits = edits
            self.words = Self.words(edits)
            self.heard = heard
        }

        /// At most six changes are named.
        static func words(_ edits: [Decide.BoardEdit]) -> String {
            let named = edits.prefix(6).map(\.words)
            let joined = named.count <= 1 ? named.joined() : named.dropLast().joined(separator: ", ")
                + ", and " + named.last!
            return "The person " + joined + " on the whiteboard."
        }
    }

    public enum Outcome: Sendable, Equatable {
        case nothing
        /// The period runs until this time unless more activity comes.
        case waiting(until: Date)
        /// The person is talking, or a reply is playing.
        case held
        /// The period ended with nothing that changes meaning; it is gone.
        case dropped([Decide.BoardEdit])
        /// Answer this period now; it is gone from the gate.
        case respond(Response)
    }

    public var wait: TimeInterval
    private var pending: [Decide.BoardEdit] = []
    private var heard: [String] = []
    private var started: Date?
    private var lastActivity: Date?
    private var isTalking = false

    public init(wait: TimeInterval = EditResponseGate.defaultWait) {
        self.wait = wait
    }

    public var isDrawing: Bool { started != nil }

    public var isEmpty: Bool { !isDrawing }

    /// The first starts a period; each one moves its end back.
    public mutating func record(_ edits: [Decide.BoardEdit], at now: Date) {
        guard !edits.isEmpty else { return }
        if started == nil { started = now }
        pending += edits
        lastActivity = now
    }

    /// Words kept as context, not answered. They move the period's end back.
    public mutating func heard(_ words: String, at now: Date) {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isDrawing, !words.isEmpty else { return }
        heard.append(words)
        lastActivity = max(lastActivity ?? now, now)
    }

    /// The direct answer covers everything so far; the period keeps running.
    public mutating func answered(at now: Date) {
        guard isDrawing else { return }
        pending = []
        heard = []
        lastActivity = max(lastActivity ?? now, now)
    }

    /// The end of talking counts as activity.
    public mutating func talking(_ talking: Bool, at now: Date) {
        if isTalking, !talking, isDrawing { lastActivity = max(lastActivity ?? now, now) }
        isTalking = talking
    }

    public mutating func poll(at now: Date) -> Outcome {
        guard isDrawing, let lastActivity else { return .nothing }
        if isTalking { return .held }
        let due = lastActivity.addingTimeInterval(wait)
        guard now >= due else { return .waiting(until: due) }
        let batch = pending
        let words = heard
        pending = []
        heard = []
        started = nil
        self.lastActivity = nil
        let meaning = Self.meaningChanging(batch)
        return meaning.isEmpty ? .dropped(batch.filter { !$0.kind.isMeaningChanging })
            : .respond(Response(edits: meaning, heard: words))
    }

    /// One edit per element in its final state, most meaningful first. Added-then-deleted is left
    /// out.
    static func meaningChanging(_ batch: [Decide.BoardEdit]) -> [Decide.BoardEdit] {
        var best: [Address: Decide.BoardEdit] = [:]
        var renames: [Address: Decide.BoardEdit] = [:]
        var order: [Address] = []
        var cancelled = Set<Address>()
        for edit in batch where edit.kind.isMeaningChanging {
            let earlier = best[edit.address]
            if case .deleted = edit.kind, let earlier, case .added = earlier.kind { cancelled.insert(edit.address) }
            if earlier == nil { order.append(edit.address) }
            if case .renamed = edit.kind {
                renames[edit.address] = renames[edit.address].map { Self.renamed($0, then: edit) } ?? edit
            }
            if earlier == nil || edit.kind.meaningRank >= earlier!.kind.meaningRank {
                best[edit.address] = edit.kind == .renamed ? renames[edit.address] : edit
            }
        }
        for (address, edit) in best {
            guard case let .added(element) = edit.kind, let rename = renames[address],
                  let label = Self.newLabel(rename.words) else { continue }
            var merged = edit
            merged.words = element == .node ? "added a box \"\(label)\"" : edit.words + " labelled \"\(label)\""
            best[address] = merged
        }
        return order.filter { !cancelled.contains($0) }.compactMap { best[$0] }
            .enumerated().sorted { a, b in
                a.element.kind.meaningRank != b.element.kind.meaningRank
                    ? a.element.kind.meaningRank > b.element.kind.meaningRank : a.offset < b.offset
            }
            .map(\.element)
    }

    /// `nil` unless the words end with ` to "…"` or ` as "…"`.
    static func newLabel(_ words: String) -> String? {
        guard let cut = Self.newLabelStart(words) else { return nil }
        var label = String(words[cut...])
        if label.hasSuffix("\"") { label.removeLast() }
        return label.isEmpty ? nil : label
    }

    private static func newLabelStart(_ words: String) -> String.Index? {
        [" to \"", " as \""].compactMap { words.range(of: $0, options: .backwards)?.upperBound }.max()
    }

    /// The first's old name, the second's new label.
    static func renamed(_ first: Decide.BoardEdit, then second: Decide.BoardEdit) -> Decide.BoardEdit {
        guard let start = Self.newLabelStart(first.words), let label = Self.newLabel(second.words) else { return second }
        var merged = second
        merged.words = String(first.words[..<start]) + label + "\""
        return merged
    }
}

extension EditResponseGate {
    /// The edit row of the urgencies in force; dev mode can change it.
    public static var urgency: Urgency { Decide.NoticeKind.edit.currentUrgency }
}
