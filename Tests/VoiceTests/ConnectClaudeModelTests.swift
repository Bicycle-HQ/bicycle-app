import Foundation
import Testing
@testable import Runtime
@testable import Work

/// The state machine behind Settings' "Connect Claude" button.
@MainActor
struct ConnectClaudeModelTests {

    /// A stand-in for the pseudo-terminal child.
    @MainActor
    final class FakeChild {
        var spawnCount = 0
        var linesSent: [String] = []
        var terminateCount = 0
        var spawnError: Error?
        private var onOutput: ((String) -> Void)?
        private var onExit: ((Int32) -> Void)?

        func emit(_ chunk: String) { onOutput?(chunk) }
        func exit(_ code: Int32) { onExit?(code) }

        func model(credentialFile: URL, timeout: Duration = .seconds(300)) -> ConnectClaudeModel {
            ConnectClaudeModel(
                credentialFile: credentialFile,
                timeout: timeout,
                spawn: { [weak self] output, exit in
                    guard let self else { return }
                    if let spawnError { throw spawnError }
                    spawnCount += 1
                    onOutput = output
                    onExit = exit
                },
                sendLine: { [weak self] line in self?.linesSent.append(line) },
                terminate: { [weak self] in self?.terminateCount += 1 }
            )
        }
    }

    static func tempCredentialFile() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("connectclaude-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(".env")
    }

    typealias Fixture = SetupTokenFlowTests

    // MARK: - Walking the happy path a chunk at a time

    @Test("idle until asked, then launching before anything has been read")
    func startsIdleAndLaunches() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())

        #expect(model.state == .idle)
        model.connect()
        #expect(model.state == .launching)
        #expect(child.spawnCount == 1)
    }

    @Test("a second Connect while one is running does not spawn a second child")
    func connectIsIdempotentWhileRunning() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        model.connect()
        #expect(child.spawnCount == 1)
    }

    @Test("the URL the CLI prints becomes the state the pane renders")
    func reachesAwaitingAuthorization() throws {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()

        child.emit(Fixture.intro)
        #expect(model.state == .launching)

        child.emit(Fixture.openingBrowser + Fixture.didntOpenHint + Fixture.hyperlinkRow)
        let url = try #require(URL(string: Fixture.fullAuthorizationURL))
        #expect(model.state == .awaitingAuthorization(url: url))
        #expect(model.authorizationURL == url)
    }

    /// Canvas reads this flag rather than opening a second tab on top of it.
    @Test("the model reports that the CLI already opened the browser")
    func noticesTheCLIOpenedTheBrowser() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        #expect(!model.cliOpenedBrowser)

        child.emit(Fixture.intro + Fixture.openingBrowser)
        #expect(model.cliOpenedBrowser)
    }

    @Test("the paste prompt opens the field for it")
    func reachesAwaitingCode() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit(Fixture.beforeApproval)
        #expect(model.state == .awaitingCode)
    }

    @Test("a submitted code is written to the child and the pane starts waiting")
    func submittingACode() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit(Fixture.beforeApproval)

        model.submit(code: "  abc123#state  ")
        #expect(child.linesSent == ["abc123#state"])
        #expect(model.state == .capturingToken)
    }

    @Test("a code submitted when nothing is asking for one is ignored")
    func submittingTooEarly() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()

        model.submit(code: "abc123")
        #expect(child.linesSent.isEmpty)
        #expect(model.state == .launching)
    }

    // MARK: - The token

    @Test("the token reaches the credential file and the flow finishes")
    func storesTheToken() throws {
        let file = Self.tempCredentialFile()
        let child = FakeChild()
        let model = child.model(credentialFile: file)
        model.connect()
        child.emit(Fixture.beforeApproval)
        model.submit(code: "abc123")
        child.emit(Fixture.tokenBlock + Fixture.exportHint)

        #expect(model.state == .done)
        #expect(DotEnv.parse(at: file)["CLAUDE_CODE_OAUTH_TOKEN"] == Fixture.fakeToken)
        // The child is not left running once its one job is done.
        #expect(child.terminateCount == 1)
    }

    /// Writing beside a key someone put there by hand must not disturb it — the same guarantee
    /// `CredentialWriter` makes, asserted through the caller that actually makes the call in production.
    @Test("an existing machine-wide key is not disturbed by the write")
    func preservesOtherKeys() throws {
        let file = Self.tempCredentialFile()
        try Data("# mine\nOPENAI_API_KEY=sk-openai-existing\n".utf8).write(to: file)

        let child = FakeChild()
        let model = child.model(credentialFile: file)
        model.connect()
        child.emit(Fixture.wholeRun)

        #expect(model.state == .done)
        let parsed = DotEnv.parse(at: file)
        #expect(parsed["OPENAI_API_KEY"] == "sk-openai-existing")
        #expect(parsed["CLAUDE_CODE_OAUTH_TOKEN"] == Fixture.fakeToken)
    }

    /// Observed on the spike: a browser that is already signed in approves without the person typing
    /// anything, and the URL, the prompt and the token can all land in one read.
    @Test("a run that approves itself finishes without stranding a paste field")
    func wholeRunInOneChunk() {
        let file = Self.tempCredentialFile()
        let child = FakeChild()
        let model = child.model(credentialFile: file)
        model.connect()
        child.emit(Fixture.wholeRun)

        #expect(model.state == .done)
        #expect(DotEnv.parse(at: file)["CLAUDE_CODE_OAUTH_TOKEN"] == Fixture.fakeToken)
    }

    /// The token is a secret in a type that a SwiftUI view will happily interpolate into a label, and this
    /// repo has already shipped one live token into a file it should not have been in.
    @Test("no rendering of the state ever contains the token")
    func theStateNeverCarriesTheToken() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit(Fixture.wholeRun)

        #expect(!String(describing: model.state).contains(Fixture.fakeToken))
        #expect(!String(reflecting: model.state).contains(Fixture.fakeToken))
        #expect(!model.progressLine.contains(Fixture.fakeToken))
    }

    // MARK: - Every way it can end badly

    @Test("a child that will not start fails with a sentence, not a silence")
    func spawnFailure() {
        struct Boom: Error {}
        let child = FakeChild()
        child.spawnError = Boom()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()

        guard case let .failed(message) = model.state else {
            Issue.record("expected failure, got \(model.state)")
            return
        }
        #expect(message.contains("claude"))
        #expect(message.hasSuffix("."))
    }

    @Test("a child that exits before printing a token fails, naming what happened")
    func exitWithoutTokenFails() async {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit(Fixture.intro)
        child.exit(1)

        guard case let .failed(message) = await eventuallyFailed(model) else {
            Issue.record("expected failure, got \(model.state)")
            return
        }
        #expect(message.hasSuffix("."))
        #expect(!message.isEmpty)
    }

    /// A child that exits AFTER handing over the token has done its job; the exit must not overwrite the success.
    @Test("an exit after the token does not undo the success")
    func exitAfterSuccessIsIgnored() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit(Fixture.wholeRun)
        child.exit(0)
        #expect(model.state == .done)
    }

    @Test("Cancel kills the child and puts the pane back where it started")
    func cancelling() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit(Fixture.beforeApproval)

        model.cancel()
        #expect(child.terminateCount == 1)
        #expect(model.state == .idle)

        // Output arriving after the kill is not acted on.
        child.emit(Fixture.tokenBlock)
        #expect(model.state == .idle)
    }

    @Test("Connect works again after a cancel")
    func reconnectAfterCancel() {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        model.cancel()
        model.connect()
        #expect(child.spawnCount == 2)
        #expect(model.state == .launching)
    }

    /// Nobody finishes a browser sign-in they walked away from, and a pane that spins forever is worse than
    /// one that says so.
    @Test("an unanswered flow gives up and says why")
    func overallTimeout() async throws {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile(), timeout: .milliseconds(40))
        model.connect()
        child.emit(Fixture.beforeApproval)

        try await Task.sleep(for: .milliseconds(400))

        guard case let .failed(message) = model.state else {
            Issue.record("expected a timeout failure, got \(model.state)")
            return
        }
        #expect(message.hasSuffix("."))
        #expect(child.terminateCount == 1)
    }

    @Test("a flow that finished in time is not later timed out")
    func timeoutDoesNotFireAfterSuccess() async throws {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile(), timeout: .milliseconds(40))
        model.connect()
        child.emit(Fixture.wholeRun)
        #expect(model.state == .done)

        try await Task.sleep(for: .milliseconds(400))
        #expect(model.state == .done)
    }

    // MARK: - The manual route

    /// A person may hold a token from another machine.
    @Test("a hand-pasted token is stored, and a malformed one is refused by name")
    func pastingATokenDirectly() throws {
        let file = Self.tempCredentialFile()
        let child = FakeChild()
        let model = child.model(credentialFile: file)

        model.save(pastedToken: "  \(Fixture.fakeToken)  ")
        #expect(model.state == .done)
        #expect(DotEnv.parse(at: file)["CLAUDE_CODE_OAUTH_TOKEN"] == Fixture.fakeToken)

        model.save(pastedToken: "hunter2")
        guard case let .failed(message) = model.state else {
            Issue.record("expected a refusal, got \(model.state)")
            return
        }
        #expect(message.contains("sk-ant-"))
        // The bad paste did not overwrite the good token.
        #expect(DotEnv.parse(at: file)["CLAUDE_CODE_OAUTH_TOKEN"] == Fixture.fakeToken)
    }

    @Test("an exit with only a fragment seen names the garble and the paste field")
    func fragmentNamesTheGarble() async {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit("   sk-ant-oat01-" + String(repeating: "x", count: 66) + "\r\n")
        child.exit(0)
        // The verdict now waits out the post-exit grace (see childExited).
        guard case let .failed(message) = await eventuallyFailed(model) else {
            Issue.record("expected failed, got \(model.state)"); return
        }
        #expect(message.contains("garbled") && message.lowercased().contains("paste"))
    }

    /// The PTY's exit event beat its last read event, so the model decided on a buffer whose tail had not arrived.
    @Test("output arriving just after exit still completes the capture")
    func lateTailCompletesTheToken() async {
        let child = FakeChild()
        let file = Self.tempCredentialFile()
        let model = child.model(credentialFile: file)
        model.connect()
        let cut = Fixture.fakeToken.index(Fixture.fakeToken.startIndex, offsetBy: 79)
        child.emit("   " + Fixture.fakeToken[..<cut])
        child.exit(0)
        #expect(model.state != .done, "nothing complete has arrived yet")
        guard case .failed = model.state else {
            child.emit(String(Fixture.fakeToken[cut...]) + "\r\n")
            #expect(await eventuallyDone(model))
            return
        }
        Issue.record("exit must open a grace window, not fail instantly on a fragment")
    }

    @Test("an exit with a fragment and no late tail still names the garble, after the grace")
    func garbleStillNamedAfterGrace() async {
        let child = FakeChild()
        let model = child.model(credentialFile: Self.tempCredentialFile())
        model.connect()
        child.emit("   sk-ant-oat01-" + String(repeating: "x", count: 66) + "\r\n")
        child.exit(0)
        let settled = await eventuallyFailed(model)
        guard case let .failed(message) = settled else {
            Issue.record("expected failed, got \(model.state)"); return
        }
        #expect(message.contains("garbled"))
    }

    private func eventuallyDone(_ model: ConnectClaudeModel) async -> Bool {
        for _ in 0..<100 {
            if case .done = model.state { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    private func eventuallyFailed(_ model: ConnectClaudeModel) async -> ConnectClaudeModel.State {
        for _ in 0..<200 {
            if case .failed = model.state { return model.state }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return model.state
    }
}
