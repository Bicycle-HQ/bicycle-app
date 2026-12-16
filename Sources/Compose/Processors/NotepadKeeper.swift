import Base
import Foundation

// Runs in its own task after the reply is committed, so speech never waits on it. Same route as the brief composer and document drafter.

/// Picks the notepad's additions (decisions, ideas, agreed wording, requirements) from the latest exchange. Most add nothing.
public struct NotepadKeeper: NotepadKeeping {

    public typealias ModelCall = DocumentDrafter.ModelCall

    /// The model's whole reply when there is nothing to add.
    public static let nothing = "NOTHING"
    public static let defaultTimeout: TimeInterval = 20
    public static let maxOutputTokens = 300
    /// At most this many bullets are added for one exchange.
    public static let maxBullets = 4
    /// Read from the notepad's end.
    static let notepadCharacterLimit = 12_000
    static let messageCharacterLimit = 4_000

    public static let systemPrompt = """
    You keep a notepad for a person working with a voice assistant. The notepad holds what they decided or agreed, so that an agent can later build from it. You are given the notepad as it is and the latest exchange.

    Add a line only for something new in the latest exchange that the notepad does not already say: a decision, an approach the person accepted, an idea the person wants to keep, wording the person agreed to (quote it exactly), or a requirement or constraint. Do not add questions, explanations, small talk, the assistant's suggestions the person did not accept, or anything the person rejected. When the exchange changes something already in the notepad, add a line that states the new version.

    Reply with each addition on its own line starting with "- ", at most \(maxBullets) lines, short and in the person's words. If nothing is worth adding, reply with exactly \(nothing).
    """

    private let call: ModelCall
    private let timeout: TimeInterval
    private let trace: @Sendable (String) -> Void

    public init(timeout: TimeInterval = NotepadKeeper.defaultTimeout,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
                call: @escaping ModelCall) {
        self.call = call
        self.timeout = timeout
        self.trace = trace
    }

    public func additions(notepad: String, exchange: [ConversationMessage]) async -> [String] {
        let spoken = Self.exchange(exchange)
        guard !spoken.isEmpty else { return [] }
        let message = Self.message(notepad: notepad, exchange: spoken)
        let call = self.call
        let timeout = self.timeout
        enum Attempt: Sendable {
            case text(String)
            case failed(String)
            case timedOut
        }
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
        switch attempt {
        case .timedOut:
            trace("notepad keeper added nothing: timed out")
            return []
        case let .failed(reason):
            trace("notepad keeper added nothing: error — \(reason)")
            return []
        case let .text(raw):
            let bullets = Self.parse(raw, notepad: notepad)
            trace("notepad keeper bullets=\(bullets.count)")
            return bullets
        }
    }

    // MARK: - The request

    /// The person's last message and the replies after it, minus Canvas's fixed lines.
    public static func exchange(_ messages: [ConversationMessage]) -> [ConversationMessage] {
        guard let last = messages.lastIndex(where: { $0.role == .user }) else { return [] }
        return messages[last...].filter { $0.role == .user || !DocumentDrafter.isCanvasLine($0) }
    }

    public static func message(notepad: String, exchange: [ConversationMessage]) -> String {
        let pad = notepad.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = pad.count > notepadCharacterLimit ? "…" + String(pad.suffix(notepadCharacterLimit)) : pad
        let lines = exchange.map { message in
            let who = message.role == .user ? "Person" : "Assistant"
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let cut = text.count > messageCharacterLimit ? String(text.prefix(messageCharacterLimit)) + "…" : text
            return "\(who): \(cut)"
        }
        return "The notepad now:\n" + (clipped.isEmpty ? "(empty)" : clipped)
            + "\n\nThe latest exchange:\n" + lines.joined(separator: "\n")
    }

    // MARK: - The output

    /// Drops a "nothing" reply, non-bullet lines, and bullets the notepad already holds word for word.
    public static func parse(_ output: String, notepad: String) -> [String] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.uppercased().hasPrefix(nothing) { return [] }
        let held = normalized(notepad)
        var bullets: [String] = []
        for raw in trimmed.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let marker = ["- ", "* ", "• "].first(where: line.hasPrefix) else { continue }
            let text = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            let key = normalized(text)
            guard !key.isEmpty, !held.contains(key), !bullets.map(normalized).contains(key) else { continue }
            bullets.append(text)
            if bullets.count == maxBullets { break }
        }
        return bullets
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
}
