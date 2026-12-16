import Foundation
import Testing
@testable import Work

// The one place a permission request becomes a question and an answer becomes
// a reply. Everything below is about the two ways that can go wrong: asking
// the person about something policy already covered (noise, and the reason
// nobody reads the questions that matter), and NOT asking about something
// policy does not cover (a write nobody approved).

/// Poll on the main actor until a condition holds.
///
/// `waitUntil` in the shared support file takes a nonisolated closure, and
/// every condition here reads `@MainActor` state on a `@MainActor` broker —
/// so this suite needs the main-actor-flavoured twin rather than a hop per
/// poll.
@MainActor
@discardableResult
private func settle(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 500_000)
    }
    return condition()
}

@MainActor
@Suite
struct PermissionBrokerTests {

    private let cwd = "/Users/me/repo"

    private func source(token: String = "tok-1") -> PermissionBroker.Source {
        PermissionBroker.Source(boardName: "canvas-mac", sessionID: "sess-1", cwd: cwd,
                                briefExcerpt: "add a rate limiter", token: token)
    }

    private func request(id: String = "req-1", tool: String, input: [String: Any],
                         suggestions: [[String: Any]] = []) -> PermissionRequest {
        let object: [String: Any] = [
            "type": "control_request",
            "request_id": id,
            "request": [
                "subtype": "can_use_tool",
                "tool_name": tool,
                "display_name": tool,
                "input": input,
                "description": "",
                "permission_suggestions": suggestions,
                "tool_use_id": "toolu_1",
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        guard case let .permissionRequest(parsed) = AgentProtocol.decode(line: String(decoding: data, as: UTF8.self))
        else { fatalError("fixture does not decode") }
        return parsed
    }

    /// Records what the hooks were handed. A class rather than an actor
    /// because the broker is `@MainActor` and so is this suite — there is one
    /// thread here, and an actor would only add hops to the assertions.
    private final class Hooks {
        var spoken: [String] = []
        /// Which request each spoken line was ABOUT — `nil` for one nobody can
        /// answer. It is what the cut is keyed on, so a hook that forgot to
        /// carry it would silence nothing.
        var spokenFor: [String?] = []
        var listened: [String] = []
    }

    // MARK: - Policy first

    /// The hooks are the expensive part — a spoken question interrupts a
    /// person. A request policy already covers must not reach them at all,
    /// which is a stronger claim than "the decision came back allow".
    @Test("a request policy allows never reaches the person")
    func policyAllowedRequestNeverAsks() async {
        let hooks = Hooks()
        let broker = PermissionBroker(policy: .confirmWrites)
        broker.speak = { @MainActor text, requestID in
            hooks.spoken.append(text)
            hooks.spokenFor.append(requestID)
        }
        broker.listenForReply = { @MainActor entry in hooks.listened.append(entry.question); return "yes" }

        let decision = await broker.ask(
            request(tool: "Write", input: ["file_path": "\(cwd)/app.swift"]), from: source())

        #expect(decision == .allow)
        #expect(hooks.spoken.isEmpty, "the person was interrupted for something policy covered")
        #expect(hooks.listened.isEmpty)
        #expect(broker.pending.isEmpty, "nothing should be left waiting on the pane")
    }

    // MARK: - Asking

    @Test("an asked request waits, shows on the pane, and resolves when it is answered")
    func askedRequestResolvesOnAnswer() async {
        let broker = PermissionBroker(policy: .confirmWrites)
        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "git status"]),
                                             from: source()) }

        #expect(await settle { broker.pending.count == 1 })
        #expect(broker.pending.first?.request.requestID == "req-1")

        broker.answer(requestID: "req-1", decision: .allow)
        #expect(await asking.value == .allow)
        #expect(broker.pending.isEmpty, "an answered question must leave the pane")
    }

    @Test("a denial carries the reason back to the agent")
    func denyCarriesTheReason() async {
        let broker = PermissionBroker(policy: .confirmWrites)
        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "rm -rf ."]),
                                             from: source()) }
        #expect(await settle { !broker.pending.isEmpty })

        broker.answer(requestID: "req-1", decision: .deny(reason: "not that one"))
        #expect(await asking.value == .deny(reason: "not that one"))
    }

    /// Two tool calls can be outstanding at once — the CLI blocks per request,
    /// not per run — and the pane has to put them in the order they arrived
    /// rather than whichever continuation happened to register first.
    @Test("two requests queue in arrival order and resolve independently")
    func twoRequestsQueueInOrder() async {
        let broker = PermissionBroker(policy: .confirmEverything)
        let first = Task { await broker.ask(request(id: "req-1", tool: "Bash", input: ["command": "ls"]),
                                            from: source()) }
        #expect(await settle { broker.pending.count == 1 })
        let second = Task { await broker.ask(request(id: "req-2", tool: "Bash", input: ["command": "pwd"]),
                                             from: source()) }
        #expect(await settle { broker.pending.count == 2 })

        #expect(broker.pending.map(\.id) == ["req-1", "req-2"], "oldest first")

        broker.answer(requestID: "req-2", decision: .deny(reason: "no"))
        #expect(await second.value == .deny(reason: "no"))
        #expect(broker.pending.map(\.id) == ["req-1"], "answering the second must not close the first")

        broker.answer(requestID: "req-1", decision: .allow)
        #expect(await first.value == .allow)
    }

    /// Silence must not leave an agent blocked forever holding a repository
    /// half-edited. Two minutes, then a denial with a reason a person can
    /// recognise as their own absence rather than as a refusal.
    @Test("nobody answering within two minutes is a denial, spoken")
    func timeoutDenies() async {
        let hooks = Hooks()
        // The clock is injected, so the test does not actually wait two
        // minutes — the number under test is the reason, not the duration.
        let broker = PermissionBroker(policy: .confirmWrites, timeoutSeconds: 120,
                                      sleep: { _ in })
        broker.speak = { @MainActor text, requestID in
            hooks.spoken.append(text)
            hooks.spokenFor.append(requestID)
        }

        let decision = await broker.ask(request(tool: "Bash", input: ["command": "ls"]), from: source())

        #expect(decision == .deny(reason: PermissionBroker.timeoutReason))
        #expect(PermissionBroker.timeoutReason.contains("two minutes"))
        #expect(broker.pending.isEmpty)
        // Polled: the agent is unblocked the instant the decision is made, and
        // telling the person happens just after — asserting on the same tick
        // would be asserting on the scheduler.
        #expect(await settle { hooks.spoken.contains { $0.contains("two minutes") } },
                "a question that expired must say so, not just go quiet")
    }

    @Test("the default timeout is two minutes")
    func defaultTimeout() {
        #expect(PermissionBroker().timeoutSeconds == 120)
    }

    /// Cancelling a run kills the child; anything it was blocked on is
    /// answered so no continuation is left suspended for a process that is
    /// already gone.
    @Test("cancelling a run denies everything it had pending, and only that run's")
    func cancellingARunDeniesItsPending() async {
        let broker = PermissionBroker(policy: .confirmEverything)
        let mine = Task { await broker.ask(request(id: "req-1", tool: "Bash", input: ["command": "ls"]),
                                           from: source(token: "tok-1")) }
        #expect(await settle { broker.pending.count == 1 })
        let other = Task { await broker.ask(request(id: "req-2", tool: "Bash", input: ["command": "ls"]),
                                            from: source(token: "tok-2")) }
        #expect(await settle { broker.pending.count == 2 })

        broker.cancelRun(token: "tok-1")

        #expect(await mine.value == .deny(reason: PermissionBroker.cancelledReason))
        #expect(broker.pending.map(\.id) == ["req-2"], "another run's question is not this run's to answer")
        broker.answer(requestID: "req-2", decision: .allow)
        _ = await other.value
    }

    // MARK: - Where the question goes

    /// A live conversation takes the question by voice; the hook says whether
    /// it could. `nil` back means nobody is listening, and only then does the
    /// question point at the board — telling someone who is talking to Canvas
    /// to go and click something would be the wrong instruction.
    @Test("with a conversation live the question goes to the voice, not to the board")
    func liveConversationTakesTheQuestion() async {
        let hooks = Hooks()
        let broker = PermissionBroker(policy: .confirmWrites)
        broker.speak = { @MainActor text, requestID in
            hooks.spoken.append(text)
            hooks.spokenFor.append(requestID)
        }
        broker.listenForReply = { @MainActor entry in hooks.listened.append(entry.question); return "allow" }

        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "ls"]), from: source()) }
        #expect(await settle { hooks.listened.count == 1 })
        #expect(hooks.spoken.isEmpty, "the voice path speaks it; speaking here too would ask twice")

        broker.answer(requestID: "req-1", decision: .allow)
        _ = await asking.value
    }

    @Test("with nobody listening the question is spoken and points at the board")
    func noListenerPointsAtTheBoard() async {
        let hooks = Hooks()
        let broker = PermissionBroker(policy: .confirmWrites)
        broker.speak = { @MainActor text, requestID in
            hooks.spoken.append(text)
            hooks.spokenFor.append(requestID)
        }
        broker.listenForReply = { @MainActor _ in nil }   // no conversation to answer with

        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "ls"]), from: source()) }
        #expect(await settle { hooks.spoken.count == 1 })
        // `first`, not `[0]`: when the question was never spoken the line
        // above has already failed, and indexing an empty array here traps
        // the whole test target rather than failing this one test.
        #expect(hooks.spoken.first?.lowercased().contains("answer on the board") == true)
        // The question is spoken UNDER its request id, or the Allow button
        // that answers it has nothing to silence (2026-08-31).
        #expect(hooks.spokenFor == ["req-1"])

        broker.answer(requestID: "req-1", decision: .allow)
        _ = await asking.value
    }

    // MARK: - Agent-decided dispatch still has concrete permissions

    @Test("agentDecides asks about a tool call that is not known read-only or an in-tree edit")
    func agentDecidesAsksAboutUnclassifiedToolCalls() async {
        let hooks = Hooks()
        let broker = PermissionBroker(policy: .agentDecides)
        broker.speak = { @MainActor text, requestID in
            hooks.spoken.append(text)
            hooks.spokenFor.append(requestID)
        }

        let asking = Task {
            await broker.ask(request(tool: "Bash", input: ["command": "ls"]), from: source())
        }
        #expect(await settle { hooks.spoken.count == 1 })
        broker.answer(requestID: "req-1", decision: .deny(reason: "no"))
        _ = await asking.value
    }

    // MARK: - The grant

    /// The CLI stops asking about in-tree edits once the suggestion is
    /// accepted, so Canvas's own policy has to stop asking too — otherwise the
    /// two disagree about what run is happening.
    @Test("accepting allow-all-edits stops the questions about later in-tree edits, for that run only")
    func acceptingTheGrantIsRemembered() async {
        let broker = PermissionBroker(policy: .confirmEverything)
        broker.listenForReply = { @MainActor _ in nil }
        broker.speak = { @MainActor _, _ in }

        let suggestion: [[String: Any]] = [["type": "setMode", "mode": "acceptEdits", "destination": "session"]]
        let first = request(id: "req-1", tool: "Write",
                            input: ["file_path": "\(cwd)/one.swift"], suggestions: suggestion)
        let asking = Task { await broker.ask(first, from: source(token: "tok-1")) }
        #expect(await settle { !broker.pending.isEmpty })
        guard let offered = broker.pending.first?.suggestion else {
            Issue.record("the pane was never offered the grant the CLI suggested"); return
        }
        broker.answer(requestID: "req-1", decision: .allowWithSuggestion(offered))
        _ = await asking.value

        // Same run: no question.
        let second = await broker.ask(request(id: "req-2", tool: "Write",
                                              input: ["file_path": "\(cwd)/two.swift"]),
                                      from: source(token: "tok-1"))
        #expect(second == .allow)

        // A different run never agreed to anything.
        let elsewhere = Task {
            await broker.ask(request(id: "req-3", tool: "Write", input: ["file_path": "\(cwd)/three.swift"]),
                             from: source(token: "tok-2"))
        }
        #expect(await settle { broker.pending.contains { $0.id == "req-3" } })
        broker.answer(requestID: "req-3", decision: .allow)
        _ = await elsewhere.value
    }

    // MARK: - The words

    @Test("the question names the board and what the agent wants to do, per tool")
    func questionWording() {
        func question(_ tool: String, _ input: [String: Any], suggestion: Bool = false) -> String {
            let suggestions: [[String: Any]] = suggestion
                ? [["type": "setMode", "mode": "acceptEdits", "destination": "session"]] : []
            return PermissionBroker.question(
                for: request(tool: tool, input: input, suggestions: suggestions), on: "canvas-mac")
        }

        #expect(question("Write", ["file_path": "/repo/app.py"]).hasPrefix(
            "The agent on canvas-mac wants to write app.py"))
        #expect(question("Edit", ["file_path": "/repo/app.py"]).contains("write app.py"))
        #expect(question("Bash", ["command": "git push origin main"]).contains("run git push origin main"))
        #expect(question("WebFetch", ["url": "https://example.com/docs/x"]).contains("fetch example.com"))
        #expect(question("mcp__linear__save_issue", [:]).contains("use linear's save_issue"))
        #expect(question("SomethingNew", [:]).contains("use SomethingNew"))
    }

    /// A long command read aloud in full is a paragraph nobody follows, and
    /// the whole of it is on the board anyway.
    @Test("a long command is cut for the ear, not read out whole")
    func longCommandIsCut() {
        let long = String(repeating: "echo hello && ", count: 20) + "true"
        let question = PermissionBroker.question(
            for: request(tool: "Bash", input: ["command": long]), on: "canvas-mac")
        #expect(question.count < long.count)
        #expect(question.contains("echo hello"))
    }

    /// It asks for a PHRASE, not a word, and for
    /// `ConfirmationGate.spokenRequest`'s measured reason: neither ASR model
    /// reliably transcribes a single word at the pace someone answering a
    /// question naturally uses. The third hand-run proved it on this exact
    /// prompt — the owner answered out loud, the transcript came back empty
    /// twice, and two minutes later he was told nobody had said anything.
    /// The dispatch prompt solved this in the same way ("yes go ahead / no
    /// stop"); this one had been left asking for "allow".
    @Test("the answer hint asks for a phrase, never a single word")
    func answerHintAsksForAPhrase() {
        let withGrant = PermissionBroker.question(
            for: request(tool: "Write", input: ["file_path": "/repo/app.py"],
                         suggestions: [["type": "setMode", "mode": "acceptEdits", "destination": "session"]]),
            on: "canvas-mac")
        #expect(withGrant.hasSuffix("Say yes allow it, or no deny it — or say allow all edits."))

        let without = PermissionBroker.question(
            for: request(tool: "Bash", input: ["command": "ls"]), on: "canvas-mac")
        #expect(without.hasSuffix("Say yes allow it, or no deny it."))
        #expect(!without.contains("allow all edits"),
                "offering a grant nobody is holding out would be a promise Canvas cannot keep")

        for hint in [withGrant, without] {
            #expect(!hint.hasSuffix("Say allow, or deny."))
            #expect(!hint.contains("Say allow, allow all edits, or deny."))
        }
    }

    /// The feed's account of what was decided, so a person scrolling back sees
    /// the answer next to the work it unblocked.
    @Test("a decision leaves one line in the run's feed, saying which way it went")
    func decisionsReachTheFeed() async {
        final class Feed { var lines: [(String, String)] = [] }
        let feed = Feed()
        let broker = PermissionBroker(policy: .confirmWrites)
        broker.onDecided = { @MainActor source, line in feed.lines.append((source.token, line)) }

        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "git status"]),
                                             from: source()) }
        #expect(await settle { !broker.pending.isEmpty })
        broker.answer(requestID: "req-1", decision: .allow)
        _ = await asking.value

        #expect(feed.lines.map(\.0) == ["tok-1"])
        #expect(feed.lines.first?.1 == "Allowed: run git status")
    }

    @Test("a refusal says so in the feed too")
    func denialsReachTheFeed() async {
        final class Feed { var lines: [String] = [] }
        let feed = Feed()
        let broker = PermissionBroker(policy: .confirmWrites)
        broker.onDecided = { @MainActor _, line in feed.lines.append(line) }

        let asking = Task { await broker.ask(request(tool: "Write", input: ["file_path": "/etc/hosts"]),
                                             from: source()) }
        #expect(await settle { !broker.pending.isEmpty })
        broker.answer(requestID: "req-1", decision: .deny(reason: "not there"))
        _ = await asking.value

        #expect(feed.lines == ["Denied: write hosts — not there"])
    }

    // MARK: - A closed question stops talking (2026-08-31)

    /// The owner, on the fourth hand-run: *"If I allow anything at any point,
    /// we should stop TTS. Like if I click on the Allow button."*
    ///
    /// The cut cannot live at any one surface, because there are three of them
    /// — the board's buttons, the notification's buttons, and a spoken answer
    /// — and a question answered on one has to go quiet for all of them. This
    /// hook is the one place every one of those converges, which is the same
    /// reason `resolve` already exists.
    ///
    /// Separate from `onClosed` rather than sharing it: `onClosed` is already
    /// taken by the notification surfaces (`AppModel` withdraws two banners
    /// with it), and one stored closure cannot have two owners.
    private final class Silences { var ids: [String] = [] }

    @Test("answering a question tells the speaker to stop, exactly once")
    func answeringSilencesTheQuestion() async {
        let silences = Silences()
        let broker = PermissionBroker(policy: .confirmWrites)
        broker.onSilence = { @MainActor requestID in silences.ids.append(requestID) }

        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "git status"]),
                                             from: source()) }
        #expect(await settle { !broker.pending.isEmpty })
        #expect(silences.ids.isEmpty, "a question that has not been answered must keep being asked")

        broker.answer(requestID: "req-1", decision: .allow)
        _ = await asking.value

        #expect(silences.ids == ["req-1"])

        // The same answer arriving twice — a click landing behind a spoken
        // "yes" — must not cut a second time, by which point the speaker could
        // be saying something else entirely.
        broker.answer(requestID: "req-1", decision: .allow)
        #expect(silences.ids == ["req-1"])
    }

    @Test("a question that expired stops talking too")
    func expirySilencesTheQuestion() async {
        let silences = Silences()
        let broker = PermissionBroker(policy: .confirmWrites, timeoutSeconds: 120, sleep: { _ in })
        broker.onSilence = { @MainActor requestID in silences.ids.append(requestID) }

        _ = await broker.ask(request(tool: "Bash", input: ["command": "ls"]), from: source())

        #expect(silences.ids == ["req-1"])
    }

    @Test("cancelling a run stops that run's question, and only that one")
    func cancellingARunSilencesItsQuestion() async {
        let silences = Silences()
        let broker = PermissionBroker(policy: .confirmEverything)
        broker.onSilence = { @MainActor requestID in silences.ids.append(requestID) }

        let mine = Task { await broker.ask(request(id: "req-1", tool: "Bash", input: ["command": "ls"]),
                                           from: source(token: "tok-1")) }
        #expect(await settle { broker.pending.count == 1 })
        let other = Task { await broker.ask(request(id: "req-2", tool: "Bash", input: ["command": "ls"]),
                                            from: source(token: "tok-2")) }
        #expect(await settle { broker.pending.count == 2 })

        broker.cancelRun(token: "tok-1")
        _ = await mine.value
        #expect(silences.ids == ["req-1"])

        broker.answer(requestID: "req-2", decision: .allow)
        _ = await other.value
        #expect(silences.ids == ["req-1", "req-2"])
    }

    @Test("teardown stops every question that was still open")
    func cancelAllSilencesEverything() async {
        let silences = Silences()
        let broker = PermissionBroker(policy: .confirmEverything)
        broker.onSilence = { @MainActor requestID in silences.ids.append(requestID) }

        let first = Task { await broker.ask(request(id: "req-1", tool: "Bash", input: ["command": "ls"]),
                                            from: source(token: "tok-1")) }
        #expect(await settle { broker.pending.count == 1 })
        let second = Task { await broker.ask(request(id: "req-2", tool: "Bash", input: ["command": "pwd"]),
                                             from: source(token: "tok-2")) }
        #expect(await settle { broker.pending.count == 2 })

        broker.cancelAll()
        _ = await first.value
        _ = await second.value

        #expect(silences.ids.sorted() == ["req-1", "req-2"])
    }

    // MARK: - What the trace has to say (2026-09-01)

    /// The trace is a product surface here, not debug residue.
    ///
    /// The hand-run this pins was "I was never asked to allow it", and the
    /// only way to answer that from a log is to be able to tell four things
    /// apart: the question was never raised; it was raised and no surface was
    /// wired; it was raised and a surface took it; it was answered somewhere
    /// the person could see. Each of those is one line below, so a later
    /// change that quietly drops one fails here rather than during the next
    /// hand-run.
    @Test("the trace says a question was raised, which surface took it, and who answered")
    func traceNamesEverySurface() async {
        let lines = Lines()
        let broker = PermissionBroker(policy: .confirmEverything)
        broker.trace = { line in MainActor.assumeIsolated { lines.all.append(line) } }
        // No conversation to put it to — the case that fell back to the board,
        // which is the surface that had gone missing.
        broker.listenForReply = { @MainActor _ in nil }
        broker.speak = { @MainActor _, _ in }
        broker.onAsked = { @MainActor _ in }

        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "git push"]),
                                             from: source()) }
        #expect(await settle { broker.pending.count == 1 })
        #expect(await settle { lines.all.contains { $0.contains("permission surface SPOKEN") } })

        broker.answer(requestID: "req-1", decision: .allow, via: "board overlay")
        _ = await asking.value

        #expect(lines.all.contains { $0.contains("permission asked request=req-1") },
                "nothing says the question was ever raised")
        #expect(lines.all.contains { $0.contains("permission surface SPOKEN request=req-1")
                                     && $0.contains("no conversation") },
                "nothing says which surface took a question with no conversation to take it")
        #expect(lines.all.contains { $0.contains("permission answered request=req-1")
                                     && $0.contains("via=board overlay") },
                "the answer does not say where the person answered from")
        #expect(lines.all.contains { $0.contains("permission withdrawn request=req-1") },
                "nothing says the other surfaces were taken down")
    }

    /// A question raised with nothing wired to `onAsked` reaches no
    /// notification surface at all. That is a wiring fault and it is silent in
    /// every other line of the trace, so it gets its own.
    @Test("a question with no notification surface wired says so")
    func traceNamesAMissingSurface() async {
        let lines = Lines()
        let broker = PermissionBroker(policy: .confirmEverything)
        broker.trace = { line in MainActor.assumeIsolated { lines.all.append(line) } }

        let asking = Task { await broker.ask(request(tool: "Bash", input: ["command": "ls"]),
                                             from: source()) }
        #expect(await settle { broker.pending.count == 1 })
        #expect(lines.all.contains { $0.contains("permission surface MISSING")
                                     && $0.contains("onAsked") })

        broker.cancelAll()
        _ = await asking.value
    }

    private final class Lines {
        var all: [String] = []
    }
}
