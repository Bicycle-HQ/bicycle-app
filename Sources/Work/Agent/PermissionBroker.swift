import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// Turns a permission request into a question for policy, then the person (voice or board buttons); never blanket-accepts.
/// Every path out of `ask` must resolve, or a runner thread parks forever; after two minutes the answer is a denial.
@MainActor
@Observable
public final class PermissionBroker {

    public struct Source: Sendable, Equatable {
        public let boardName: String
        public let sessionID: String
        public let cwd: String
        public let briefExcerpt: String
        public let token: String

        public init(boardName: String, sessionID: String, cwd: String,
                    briefExcerpt: String, token: String) {
            self.boardName = boardName
            self.sessionID = sessionID
            self.cwd = cwd
            self.briefExcerpt = briefExcerpt
            self.token = token
        }
    }

    public struct Pending: Identifiable, Sendable, Equatable {
        public var id: String { request.requestID }
        public let request: PermissionRequest
        public let source: Source
        /// Generated once so the spoken and shown questions never differ.
        public let question: String
        /// Carried, not re-derived: it holds the policy reason.
        public let writtenQuestion: String
        /// `nil` shows no "Allow all edits" button.
        public let suggestion: PermissionSuggestion?
        public let askedAt: Date
        public let expiresAt: Date
    }

    // MARK: - Reasons

    /// Shared by voice, feed and the agent's denial message so they cannot drift.
    public static let timeoutReason = "nobody answered within two minutes"
    public static let cancelledReason = "the run was cancelled"
    public static let deniedReason = "you said no"

    // MARK: - State

    public private(set) var pending: [Pending] = []

    /// Read per request, so a Settings change applies to the next question.
    @ObservationIgnored public var policy: DispatchPolicy

    /// The second parameter is the request id the sentence is about, so an answer can cut it off; `nil` when nothing can answer it.
    @ObservationIgnored public var speak: (@MainActor (String, String?) async -> Void)?

    /// Returns `nil` only when no live conversation took the question, which sends it to the board.
    /// Answers come back through `answer(requestID:decision:)`, the same door the buttons use.
    @ObservationIgnored public var listenForReply: (@MainActor (Pending) async -> String?)?

    @ObservationIgnored public var onDecided: (@MainActor (Source, String) -> Void)?

    /// Fires on open for notifications, in both the voice and no-voice cases.
    @ObservationIgnored public var onAsked: (@MainActor (Pending) -> Void)?

    /// Lets persistent surfaces (Notification Centre) withdraw an answered question.
    @ObservationIgnored public var onClosed: (@MainActor (String) -> Void)?

    /// Answering from any surface stops the spoken question.
    /// Separate from `onClosed`, which the notification surfaces already own.
    @ObservationIgnored public var onSilence: (@MainActor (String) -> Void)?

    @ObservationIgnored public var trace: ((String) -> Void)?

    /// When set, the consent coordinator speaks and times out asked questions; `timeoutSeconds` stays the outer bound.
    @ObservationIgnored public var consent: (@MainActor (Pending) -> Void)?

    /// When set, answers go to the consent coordinator first so one answer wins across surfaces. Returns whether it took it.
    @ObservationIgnored public var routeAnswer: (@MainActor (String, PermissionDecision, String) -> Bool)?

    public let timeoutSeconds: TimeInterval
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void

    @ObservationIgnored private var waiting: [String: CheckedContinuation<PermissionDecision, Never>] = [:]

    /// Per run, never global: a grant to one brief is not a grant to the next.
    @ObservationIgnored private var editGrants: Set<String> = []

    public init(
        policy: DispatchPolicy = .confirmWrites,
        timeoutSeconds: TimeInterval = 120,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64((seconds * 1_000_000_000).rounded()))
        }
    ) {
        self.policy = policy
        self.timeoutSeconds = timeoutSeconds
        self.sleep = sleep
    }

    // MARK: - Asking

    /// The agent is blocked until this returns, so every path resolves.
    public func ask(_ request: PermissionRequest, from source: Source) async -> PermissionDecision {
        // `claudeNames` reads files only and returns [] on error, so the call is asked about as before.
        let connected = request.toolName.hasPrefix("mcp__")
            ? ConnectedMCPServers.claudeNames(cwd: source.cwd) : []
        switch PermissionPolicy.decide(request: request, cwd: source.cwd, policy: policy,
                                       editsGranted: editGrants.contains(source.token),
                                       connectedMCPServers: connected) {
        case .allow:
            trace?("permission allowed by policy \(policy.rawValue): \(request.toolName)")
            note(source, "Allowed: \(Self.verbPhrase(for: request))")
            return .allow
        case let .ask(reason):
            return await put(request, from: source, reason: reason)
        }
    }

    private func put(_ request: PermissionRequest, from source: Source,
                     reason: String?) async -> PermissionDecision {
        let now = Date()
        let entry = Pending(
            request: request,
            source: source,
            question: Self.question(for: request, on: source.boardName, policyReason: reason),
            writtenQuestion: Self.writtenQuestion(for: request, on: source.boardName,
                                                  policyReason: reason),
            // Only an edits grant becomes a button; any other `setMode` would grant what the person did not agree to.
            suggestion: request.suggestions.first(where: \.grantsEdits),
            askedAt: now,
            expiresAt: now.addingTimeInterval(timeoutSeconds)
        )
        pending.append(entry)
        trace?("permission asked request=\(request.requestID) board=\(source.boardName) "
               + "session=\(source.sessionID) token=\(source.token) \(entry.question)")
        // Before the voice path: the notification covers a person looking at another app.
        if onAsked == nil {
            // A missing `onAsked` is a wiring fault, invisible elsewhere in the trace.
            trace?("permission surface MISSING request=\(request.requestID) — nothing is wired to onAsked")
        }
        onAsked?(entry)

        if let consent {
            consent(entry)
            armTimeout(for: request.requestID)
            return await withCheckedContinuation { continuation in
                guard pending.contains(where: { $0.id == request.requestID }) else {
                    continuation.resume(returning: .deny(reason: Self.cancelledReason))
                    return
                }
                waiting[request.requestID] = continuation
            }
        }

        // Separate task: `listenForReply` blocks until the answer, and the continuation must be registered first.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let listen = self.listenForReply, let heard = await listen(entry) {
                self.trace?("permission surface SPOKEN request=\(request.requestID) "
                            + "into the live conversation (\(heard))")
                return
            }
            // Say it anyway; an unasked question is an unexplained two-minute pause.
            guard let speak = self.speak else {
                self.trace?("permission surface MISSING request=\(request.requestID) — "
                            + "no conversation and nothing wired to speak")
                return
            }
            self.trace?("permission surface SPOKEN request=\(request.requestID) "
                        + "with no conversation — pointing at the board")
            await speak(entry.question + " " + Self.boardSuffix, request.requestID)
        }

        armTimeout(for: request.requestID)

        return await withCheckedContinuation { continuation in
            // A cancel or timeout may have closed it during the hop; resolving here keeps the runner from parking.
            guard pending.contains(where: { $0.id == request.requestID }) else {
                continuation.resume(returning: .deny(reason: Self.cancelledReason))
                return
            }
            waiting[request.requestID] = continuation
        }
    }

    private func armTimeout(for requestID: String) {
        Task { [weak self, timeoutSeconds, sleep] in
            await sleep(timeoutSeconds)
            await self?.expire(requestID)
        }
    }

    private func expire(_ requestID: String) async {
        guard let entry = pending.first(where: { $0.id == requestID }) else { return }
        trace?("permission expired request=\(requestID)")
        resolve(requestID, with: .deny(reason: Self.timeoutReason))
        guard consent == nil else { return }
        // Spoken either way, so the person knows the agent stopped waiting.
        await speak?("Nobody answered within two minutes, so I told the agent on \(entry.source.boardName) no.", nil)
    }

    // MARK: - Answering

    /// The one door for every surface, so a click and a spoken answer cannot disagree. `via` is for the trace only.
    public func answer(requestID: String, decision: PermissionDecision, via route: String = "unattributed") {
        if let routeAnswer, routeAnswer(requestID, decision, route) { return }
        decide(requestID: requestID, decision: decision, via: route)
    }

    /// Returns whether the question was still open.
    @discardableResult
    public func decide(requestID: String, decision: PermissionDecision, via route: String = "unattributed") -> Bool {
        guard let entry = pending.first(where: { $0.id == requestID }) else {
            trace?("permission answer ignored request=\(requestID) via=\(route) — no longer open")
            return false
        }
        if case let .allowWithSuggestion(suggestion) = decision, suggestion.grantsEdits {
            // The CLI stops asking about in-tree edits for the rest of the run; policy must agree.
            editGrants.insert(entry.source.token)
        }
        trace?("permission answered request=\(requestID) \(Self.describe(decision)) via=\(route)")
        resolve(requestID, with: decision)
        return true
    }

    /// Answers anything the run was blocked on, so no continuation outlives its process.
    public func cancelRun(token: String) {
        for entry in pending where entry.source.token == token {
            resolve(entry.id, with: .deny(reason: Self.cancelledReason))
        }
        editGrants.remove(token)
    }

    public func cancelAll() {
        for entry in pending {
            resolve(entry.id, with: .deny(reason: Self.cancelledReason))
        }
        editGrants.removeAll()
    }

    private func resolve(_ requestID: String, with decision: PermissionDecision) {
        guard let index = pending.firstIndex(where: { $0.id == requestID }) else { return }
        let entry = pending.remove(at: index)
        // Traced before the hooks fire so the withdrawal lines follow it.
        trace?("permission withdrawn request=\(requestID) \(Self.describe(decision)) "
               + "— every surface is being taken down")
        onClosed?(requestID)
        // Every close comes through here, so the speech cut lives here.
        onSilence?(requestID)
        note(entry.source, Self.feedLine(for: entry.request, decision: decision))
        waiting.removeValue(forKey: requestID)?.resume(returning: decision)
    }

    private func note(_ source: Source, _ line: String) {
        onDecided?(source, line)
    }

    // MARK: - The words

    public static let boardSuffix = "Answer on the board."

    /// Short and does not repeat the question: the person needs to know where to answer.
    public static let leftOnBoard = "I couldn't make out an answer, so I'll leave it on the board."

    /// Named per tool: the file, command or host is what lets the person decide without looking.
    public static func question(
        for request: PermissionRequest, on boardName: String, policyReason reason: String? = nil
    ) -> String {
        let hint = request.suggestions.contains(where: \.grantsEdits)
            ? "\(answerHint) — or say allow all edits."
            : "\(answerHint)."
        return (parts(for: request, on: boardName, policyReason: reason) + [hint])
            .joined(separator: " ")
    }

    /// Same as the spoken question without the answer hint, which is wrong on a banner with buttons.
    public static func writtenQuestion(
        for request: PermissionRequest, on boardName: String, policyReason reason: String? = nil
    ) -> String {
        parts(for: request, on: boardName, policyReason: reason).joined(separator: " ")
    }

    private static func parts(
        for request: PermissionRequest, on boardName: String, policyReason reason: String?
    ) -> [String] {
        var parts: [String] = []
        // The reason first: it answers "why am I being asked?"
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            parts.append("This would \(stripTerminator(reason)), which can't be undone.")
        }
        parts.append("The agent on \(boardName) wants to \(verbPhrase(for: request)) — allow?")
        return parts
    }

    /// A phrase, not a word: one-word answers fall below the ASR floor (`Tests/Fixtures/tc1`, see `ConfirmationGate.spokenRequest`).
    static let answerHint = "Say yes allow it, or no deny it"

    /// The full command is on the board.
    static let maxSpokenCommand = 60

    public static func actionPhrase(for request: PermissionRequest) -> String {
        verbPhrase(for: request)
    }

    static func verbPhrase(for request: PermissionRequest) -> String {
        // The server name tells the person whose data is touched.
        if request.toolName.hasPrefix("mcp__") {
            let parts = request.toolName.dropFirst("mcp__".count).components(separatedBy: "__")
            if parts.count >= 2, !parts[0].isEmpty {
                return "use \(parts[0])'s \(parts.dropFirst().joined(separator: "__"))"
            }
        }

        switch request.toolName {
        case "Write", "Edit", "MultiEdit", "NotebookEdit":
            guard let path = PermissionPolicy.path(in: request) else { return "write a file" }
            return "write \((path as NSString).lastPathComponent)"
        case "Bash":
            guard let command = request.string("command"), !command.isEmpty else { return "run a command" }
            return "run \(clamp(command.replacingOccurrences(of: "\n", with: " "), to: maxSpokenCommand))"
        case "WebFetch":
            guard let url = request.string("url"), let host = URL(string: url)?.host else { return "fetch a page" }
            return "fetch \(host)"
        case "ProjectMapRead":
            return "read this project's files to build its initial map"
        default:
            return "use \(request.toolName)"
        }
    }

    static func feedLine(for request: PermissionRequest, decision: PermissionDecision) -> String {
        switch decision {
        case .allow, .allowWithSuggestion, .answered:
            return "Allowed: \(verbPhrase(for: request))"
        case let .deny(reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "Denied: \(verbPhrase(for: request))"
                : "Denied: \(verbPhrase(for: request)) — \(trimmed)"
        }
    }

    private static func describe(_ decision: PermissionDecision) -> String {
        switch decision {
        case .allow: return "allow"
        case .allowWithSuggestion: return "allow+grant"
        case .answered: return "answered"
        case let .deny(reason): return "deny(\(reason))"
        }
    }

    /// Read mid-sentence, so no trailing full stop.
    private static func stripTerminator(_ text: String) -> String {
        var out = text
        while let last = out.last, last == "." || last == "!" || last == "?" { out.removeLast() }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// A sentence cut mid-word sounds like a fault.
    private static func clamp(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let window = text.prefix(limit)
        guard let lastSpace = window.lastIndex(of: " "), lastSpace != window.startIndex else {
            return String(window) + "…"
        }
        return String(window[window.startIndex..<lastSpace]) + "…"
    }
}
