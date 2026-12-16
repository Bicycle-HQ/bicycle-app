import Base
import Runtime
import KnowledgeBase
import Foundation

/// Connect runs `claude setup-token` and stores the token in the Canvas .env.
/// The spawn is injected: setup-token needs a pty, which the test target cannot spawn.
@MainActor
@Observable
public final class ConnectClaudeModel {

    /// No case carries the token: state enums get interpolated into UI text.
    public enum State: Equatable, Sendable {
        case idle
        case launching
        case awaitingAuthorization(url: URL)
        case awaitingCode
        case capturingToken
        case done
        case failed(String)

        var isFinished: Bool {
            switch self {
            case .done, .failed, .idle: return true
            case .launching, .awaitingAuthorization, .awaitingCode, .capturingToken: return false
            }
        }
    }

    public typealias Spawn = @MainActor (
        _ onOutput: @escaping @MainActor (String) -> Void,
        _ onExit: @escaping @MainActor (Int32) -> Void
    ) throws -> Void

    public private(set) var state: State = .idle

    /// The pane skips opening the URL when the CLI already did; two tabs can approve in the wrong one.
    public private(set) var cliOpenedBrowser = false

    public var authorizationURL: URL? {
        if case let .awaitingAuthorization(url) = state { return url }
        return foundURL
    }

    private let credentialFile: URL
    private let timeout: Duration
    private let spawn: Spawn
    private let sendLine: @MainActor (String) -> Void
    private let terminate: @MainActor () -> Void

    private var buffer = ""
    private var foundURL: URL?
    private var running = false
    private var timeoutTask: Task<Void, Never>?

    /// The CLI's documented variable, and first in `VoiceCredential`'s lookup order.
    public static let credentialKey = "CLAUDE_CODE_OAUTH_TOKEN"

    public init(
        credentialFile: URL = SupportDirectories.supportDirectory.appendingPathComponent(".env"),
        timeout: Duration = .seconds(300),
        spawn: @escaping Spawn,
        sendLine: @escaping @MainActor (String) -> Void,
        terminate: @escaping @MainActor () -> Void
    ) {
        self.credentialFile = credentialFile
        self.timeout = timeout
        self.spawn = spawn
        self.sendLine = sendLine
        self.terminate = terminate
    }

    // MARK: - What the pane shows while it waits

    /// Kept here so a test can assert it never contains the token.
    public var progressLine: String {
        switch state {
        case .idle:
            return ""
        case .launching:
            return "Starting the Claude sign-in…"
        case .awaitingAuthorization:
            return "Approve the sign-in in your browser."
        case .awaitingCode:
            return "Paste the code from your browser below."
        case .capturingToken:
            return "Finishing up…"
        case .done:
            return "Connected. Every board can talk."
        case let .failed(message):
            return message
        }
    }

    // MARK: - The flow

    public func connect() {
        guard !running else { return }

        buffer = ""
        foundURL = nil
        cliOpenedBrowser = false
        state = .launching
        running = true

        do {
            try spawn({ [weak self] chunk in self?.receive(chunk) },
                      { [weak self] code in self?.childExited(code) })
        } catch {
            running = false
            // Names the command: the usual cause is `claude` missing from a GUI app's PATH.
            fail("Bicycle could not start `claude setup-token`. Check that the claude CLI is installed and on your PATH.")
            return
        }

        armTimeout()
    }

    public func submit(code: String) {
        guard case .awaitingCode = state else { return }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sendLine(trimmed)
        state = .capturingToken
    }

    public func cancel() {
        guard running else { return }
        finish(with: .idle)
    }

    public func save(pastedToken: String) {
        let trimmed = pastedToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SetupTokenFlow.isPlausibleToken(trimmed) else {
            fail("That does not look like a Claude token. They begin with `sk-ant-` and are about a hundred characters long.")
            return
        }
        store(trimmed)
    }

    // MARK: - Reading the child

    private func receive(_ chunk: String) {
        guard running else { return }
        buffer += chunk

        if SetupTokenFlow.announcedBrowserLaunch(in: buffer) { cliOpenedBrowser = true }
        if foundURL == nil { foundURL = SetupTokenFlow.authorizationURL(in: buffer) }

        // Token first: a signed-in browser can deliver URL, prompt and token in a single read.
        if let token = SetupTokenFlow.extractToken(in: buffer) {
            store(token)
            return
        }

        if SetupTokenFlow.looksLikeCodePrompt(buffer) {
            state = .awaitingCode
            return
        }

        // Never regress: a redraw can repaint an earlier line.
        if case .launching = state, let url = foundURL {
            state = .awaitingAuthorization(url: url)
        }
    }

    private func childExited(_ code: Int32) {
        guard running else { return }
        if let token = SetupTokenFlow.extractToken(in: buffer) {
            store(token)
            return
        }
        // The exit and the final read race; a one-second grace lets `receive` finish the capture.
        guard graceTask == nil else { return }
        graceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.decideAfterExit(code)
        }
    }

    private var graceTask: Task<Void, Never>?

    public var trace: (@Sendable (String) -> Void)?

    /// Failure only. The dump is redacted and written beside the credential file, never into it.
    private func dumpCapture(reason: String) {
        let dump = "reason: \(reason)\nbytes: \(buffer.utf8.count)\n---\n" + SetupTokenFlow.redactedDump(buffer)
        let url = credentialFile.deletingLastPathComponent().appendingPathComponent("connect-debug.txt")
        try? dump.write(to: url, atomically: true, encoding: .utf8)
        trace?("connect capture failed (\(reason)) — redacted dump at \(url.path)")
    }

    private func decideAfterExit(_ code: Int32) {
        guard running else { return }
        if let token = SetupTokenFlow.extractToken(in: buffer) {
            store(token)
            return
        }
        if SetupTokenFlow.sawTruncatedToken(in: buffer) {
            // A repaint split the token; the token was minted, so the person can paste it instead.
            dumpCapture(reason: "garbled")
            fail("The token came through garbled on capture. If the terminal window showed it, "
                 + "use \u{201C}paste a token instead\u{201D} below; otherwise run Connect again.")
            return
        }
        dumpCapture(reason: "no token, exit \(code)")
        fail("The Claude sign-in ended without producing a token (exit \(code)). "
             + "Running `claude setup-token` in a terminal will show why.")
    }

    private func store(_ token: String) {
        do {
            try CredentialWriter.upsert(key: Self.credentialKey, value: token, into: credentialFile)
            finish(with: .done)
        } catch {
            // `CredentialWriter.Failure` never renders the value; a generic `\(error)` might.
            let reason = (error as? CredentialWriter.Failure)?.description
                ?? "Bicycle could not write to \(credentialFile.path)."
            finish(with: .failed(reason))
        }
    }

    private func fail(_ message: String) {
        finish(with: .failed(message))
    }

    /// Single exit from a running flow, so in-flight output cannot resurrect a cancelled flow.
    private func finish(with state: State) {
        if running { terminate() }
        running = false
        timeoutTask?.cancel()
        timeoutTask = nil
        graceTask?.cancel()
        graceTask = nil
        trace?("connect state -> \(Self.describe(state))")
        self.state = state
    }

    /// State names only; buffer content can hold the secret.
    private static func describe(_ state: State) -> String {
        switch state {
        case .idle: "idle"
        case .launching: "launching"
        case .awaitingAuthorization: "awaitingAuthorization"
        case .awaitingCode: "awaitingCode"
        case .capturingToken: "capturingToken"
        case .done: "done"
        case let .failed(message): "failed(\(message.prefix(80)))"
        }
    }

    private func armTimeout() {
        timeoutTask?.cancel()
        let limit = timeout
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            guard let self, self.running else { return }
            self.fail("The sign-in was not completed in time. Press Connect to try again.")
        }
    }
}
