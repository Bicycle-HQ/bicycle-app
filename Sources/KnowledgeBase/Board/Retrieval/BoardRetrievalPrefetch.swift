import Foundation

/// Retrieval never blocks the turn. It runs on partials; the request uses a result only if it is
/// ready and matches the final transcript's content words. One retrieval at a time; `gated` waits
/// for `open`.
public actor BoardRetrievalPrefetch {
    private let retriever: any BoardRetrieving
    private let trace: @Sendable (String) -> Void
    public let gated: Bool
    private var gateOpen = false
    /// An answer about a partial not among them belongs to an earlier turn.
    private var closedPartials: Set<String> = []
    private var latestClosedPartial: String?

    private var turn = 0
    private var running: Set<String>?
    private var queued: (text: String, words: Set<String>)?
    private var ready: (words: Set<String>, passages: [BoardPassage], files: [BoardFile])?
    /// Matching still uses the transcript's words only.
    private var previousTurn = ""
    private var settledWaiters: [CheckedContinuation<Void, Never>] = []

    public init(retriever: any BoardRetrieving, gated: Bool = false,
                trace: @escaping @Sendable (String) -> Void = { _ in }) {
        self.retriever = retriever
        self.gated = gated
        self.trace = trace
    }

    /// While the gate is closed the partial is only remembered.
    public func offer(_ partial: String) {
        if gated && !gateOpen {
            // Trimmed, as the speculative router quotes the partial it answered.
            let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            closedPartials.insert(text)
            latestClosedPartial = text
            return
        }
        search(partial)
    }

    /// Opens the gate for the rest of the turn. A later no does not close it; an unknown partial changes nothing.
    public func open(partial: String, operationID: UUID?, needsBoardMemory: Double) {
        let partial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard gated, !gateOpen, closedPartials.contains(partial) else { return }
        gateOpen = true
        let operation = operationID.map { " op=\($0)" } ?? ""
        trace("speculative rag opened by jev\(operation) partial=\(Self.quote(partial)) "
              + "needs_board_memory=" + String(format: "%.2f", needsBoardMemory))
        let latest = latestClosedPartial
        closedPartials = []
        latestClosedPartial = nil
        search(partial)
        if let latest, latest != partial { search(latest) }
    }

    private func search(_ partial: String) {
        let words = Self.contentWords(partial)
        guard !words.isEmpty else { return }
        if running != nil {
            queued = running == words ? nil : (partial, words)
            return
        }
        if ready?.words == words { return }
        start(partial, words: words)
    }

    private func start(_ text: String, words: Set<String>) {
        running = words
        let turn = self.turn
        let retriever = self.retriever
        let query = previousTurn.isEmpty ? text : previousTurn + "\n" + text
        Task.detached(priority: .userInitiated) {
            let passages = (try? await retriever.retrieve(query: query)) ?? []
            // Read here, off the request path.
            let files = await retriever.files(for: passages)
            await self.finished(turn: turn, words: words, passages: passages, files: files)
        }
    }

    public func setPreviousTurn(_ text: String) {
        previousTurn = String(text.prefix(1_000))
    }

    private func finished(turn: Int, words: Set<String>, passages: [BoardPassage], files: [BoardFile]) {
        running = nil
        if turn == self.turn { ready = (words, passages, files) }
        if let next = queued, turn == self.turn {
            queued = nil
            start(next.text, words: next.words)
            return
        }
        queued = nil
        let waiters = settledWaiters
        settledWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Never waits. Ends the turn.
    public func takeFiles(for utterance: String) -> [BoardFile]? {
        guard let passages = take(for: utterance) else { return nil }
        return passages.isEmpty ? [] : lastTakenFiles
    }

    private var lastTakenFiles: [BoardFile] = []

    /// Never waits. Ends the turn.
    public func takeFilesAndPassages(for utterance: String) -> (files: [BoardFile], passages: [BoardPassage])? {
        guard let passages = take(for: utterance) else { return nil }
        return (passages.isEmpty ? [] : lastTakenFiles, passages)
    }

    /// Never waits; does not end the turn.
    public func readyFiles() -> [BoardFile] {
        ready?.files ?? []
    }

    /// Never waits. Ends the turn.
    public func take(for utterance: String) -> [BoardPassage]? {
        defer { endTurn() }
        let words = Self.contentWords(utterance)
        guard let ready, !words.isEmpty else {
            trace("board retrieval prefetch: \(running == nil ? "none" : "not ready"); request sent without it")
            return nil
        }
        guard ready.words == words else {
            trace("board retrieval prefetch: retrieved for other words; request sent without it")
            return nil
        }
        trace("board retrieval prefetch: used \(ready.passages.count) passage(s) from \(ready.files.count) file(s)")
        lastTakenFiles = ready.files
        return ready.passages
    }

    public func endTurn() {
        if gated && !gateOpen && !closedPartials.isEmpty {
            trace("speculative rag not opened by jev this turn; nothing searched while speaking "
                  + "(\(closedPartials.count) partial(s))")
        }
        gateOpen = false
        closedPartials = []
        latestClosedPartial = nil
        turn += 1
        ready = nil
        queued = nil
    }

    static func quote(_ text: String) -> String {
        let clipped = text.count > 80 ? String(text.prefix(80)) + "…" : text
        return "\"\(clipped)\""
    }

    /// For tests.
    public func settled() async {
        guard running != nil else { return }
        await withCheckedContinuation { settledWaiters.append($0) }
    }

    // MARK: - Matching

    /// A final transcript differing from the partial only in these, case or punctuation, is the same question.
    static let fillerWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "um", "uh", "uhm", "hmm", "er", "ah", "oh", "like", "okay",
        "ok", "well", "just", "actually", "really", "please", "hey", "can", "could", "would", "will", "you",
        "your", "i", "me", "my", "we", "our", "us", "it", "its", "it's", "this", "that", "these", "those",
        "is", "are", "was", "were", "be", "been", "am", "do", "does", "did", "to", "of", "in", "on", "at",
        "for", "with", "about", "from", "by", "as", "what", "whats", "what's", "how", "why", "where", "when",
        "who", "which", "there", "here", "then", "tell", "know", "mean", "right",
    ]

    public static func contentWords(_ text: String) -> Set<String> {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
        return Set(words.filter { !fillerWords.contains($0) })
    }
}

// MARK: - recall's background fallback

/// A background agent, through the app's lookup lane.
public protocol RecallFallback: Sendable {
    func dispatch(question: String) async -> (any RecallDispatch)?
}

public protocol RecallDispatch: Sendable {
    /// Returns false when it had already answered or ended.
    func cancelIfUnanswered() async -> Bool
}
