import Base
import Foundation

// One tool-free call writes the walk's notes; the map's order and cards are fixed, and an unchanged card gets no note.

/// Writes the gist and the changed cards' notes for a change map walk.
public struct ChangeMapNarrator: ChangeMapNarrating {

    public typealias ModelCall = DocumentDrafter.ModelCall

    public static let defaultTimeout: TimeInterval = 30
    public static let maxOutputTokens = 1_500
    static let hunkCharacterLimit = 3_000
    static let totalCharacterLimit = 40_000

    public static let systemPrompt = """
    You narrate a walk through a pull request for a person listening to a voice assistant. Each changed function of the pull request is a card on screen, shown with its diff hunk. Bicycle shows the cards one at a time, in the order given, and says your note for the card in view.

    Write:
    - "gist": two sentences on what the pull request changes and why it matters, said while the whole map is in view.
    - "notes": for each changed card, by its id, one or two sentences on what changed in that function and what it means for the code that calls it. Say what the change does, not how the diff looks.

    Everything you write is spoken aloud. Plain English sentences only: no symbols, no code, no backticks, no quotes, no file paths, no line numbers, no markdown. Name a function as words, the way a person would say it ("run shard split query"). Do not number the cards and do not say "this card".

    Reply with one JSON object only: {"gist": "...", "notes": {"c1": "...", "c3": "..."}}. Write a note only for the changed card ids you are given.
    """

    private let call: ModelCall
    private let timeout: TimeInterval
    private let trace: @Sendable (String) -> Void

    public init(timeout: TimeInterval = ChangeMapNarrator.defaultTimeout,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
                call: @escaping ModelCall) {
        self.call = call
        self.timeout = timeout
        self.trace = trace
    }

    public func notes(for map: ChangeMap) async -> ChangeMapNotes? {
        let changed = map.cards.filter(\.changed)
        guard !changed.isEmpty else {
            trace("change map notes skipped: no changed card")
            return nil
        }
        let message = Self.message(for: map)
        let call = self.call
        let timeout = self.timeout
        enum Attempt: Sendable {
            case text(String)
            case failed(String)
            case timedOut
        }
        let started = Date()
        let attempt: Attempt = await withTaskGroup(of: Attempt?.self) { group in
            group.addTask {
                do {
                    return .text(try await call(Self.systemPrompt, message))
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            group.addTask {
                try? await sleepWithoutStalling(seconds: timeout)
                return Task.isCancelled ? nil : .timedOut
            }
            var first: Attempt = .timedOut
            while let next = await group.next() {
                if let next { first = next; break }
            }
            group.cancelAll()
            return first
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        switch attempt {
        case .timedOut:
            trace("change map notes timed out ms=\(ms)")
            return nil
        case let .failed(reason):
            trace("change map notes failed ms=\(ms) error=\(reason)")
            return nil
        case let .text(raw):
            guard let notes = Self.parse(raw, changedIDs: Set(changed.map(\.id))) else {
                trace("change map notes unreadable ms=\(ms) chars=\(raw.count)")
                return nil
            }
            trace("change map notes written ms=\(ms) notes=\(notes.notes.count) of \(changed.count)")
            return notes
        }
    }

    // MARK: - The request

    static func message(for map: ChangeMap) -> String {
        var lines = ["<pull_request>", map.title, "</pull_request>", "", "<cards>"]
        var budget = totalCharacterLimit
        for card in map.cards {
            lines.append("<card id=\"\(card.id)\" function=\"\(card.function)\" file=\"\(card.path)\" "
                         + "status=\"\(card.changed ? "changed" : "unchanged")\">")
            if card.changed {
                let hunk = String(card.hunk.prefix(min(hunkCharacterLimit, max(0, budget))))
                budget -= hunk.count
                lines.append(hunk)
            }
            lines.append("</card>")
        }
        lines.append("</cards>")
        return lines.joined(separator: "\n")
    }

    // MARK: - The output

    /// Read leniently, first `{` to last `}`; notes for unchanged ids are dropped.
    static func parse(_ raw: String, changedIDs: Set<String>) -> ChangeMapNotes? {
        guard let open = raw.firstIndex(of: "{"), let close = raw.lastIndex(of: "}"), open < close,
              let data = String(raw[open...close]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let gist = spoken(object["gist"] as? String ?? "")
        var notes: [String: String] = [:]
        for (id, value) in object["notes"] as? [String: Any] ?? [:] where changedIDs.contains(id) {
            let note = spoken(value as? String ?? "")
            if !note.isEmpty { notes[id] = note }
        }
        guard !gist.isEmpty || !notes.isEmpty else { return nil }
        return ChangeMapNotes(gist: gist, notes: notes)
    }

    static func spoken(_ text: String) -> String {
        let marks = Set("`*#<>{}[]|\\")
        let cleaned = String(text.compactMap { marks.contains($0) ? nil : $0 == "_" ? " " : $0 })
        return cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
