import Foundation
import Testing
@testable import Base
@testable import Work

// What Canvas may answer on the person's behalf, and what it may not.
//
// The rule this suite exists to hold is the last one: an edit OUTSIDE the
// run's own directory is never auto-allowed, under any policy. `acceptEdits`
// — the flag this replaces — did not make that distinction, and a headless
// board pointed at a scratch repo could have written anywhere on the disk
// without a word to anyone.

@Suite
struct PermissionPolicyTests {

    private let cwd = "/Users/me/repo"

    private func request(tool: String, input: [String: Any],
                         suggestions: [[String: Any]] = []) -> PermissionRequest {
        let object: [String: Any] = [
            "type": "control_request",
            "request_id": "req-1",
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

    // MARK: - Read-only tools (2026-08-31, the 300-second lookups)

    /// Two real lookups died at their timeout because every `Read`, `Grep`
    /// and `Glob` in them was put to the person as a question nobody was
    /// answering. "Confirm writes" is about writes: a tool that cannot
    /// change anything is not what the setting exists to intercept.
    @Test("read-only tools are auto-allowed under confirmWrites",
          arguments: ["Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch", "NotebookRead", "ProjectMapRead"])
    func readsAreAllowedUnderConfirmWrites(tool: String) {
        let verdict = PermissionPolicy.decide(
            request: request(tool: tool, input: ["file_path": "/anywhere/at/all.txt"]),
            cwd: cwd, policy: .confirmWrites)
        #expect(verdict == .allow, "\(tool) cannot write; confirming it is friction, not safety")
    }

    @Test("read-only tools are auto-allowed under agentDecides — strictly looser than confirmWrites")
    func readsAreAllowedUnderAgentDecides() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Grep", input: ["pattern": "x"]), cwd: cwd, policy: .agentDecides)
        #expect(verdict == .allow)
    }

    @Test("confirmEverything still asks about reads — that setting exists to see everything")
    func confirmEverythingStillAsksAboutReads() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Read", input: ["file_path": "/x"]), cwd: cwd, policy: .confirmEverything)
        guard case .ask = verdict else { Issue.record("expected ask, got \(verdict)"); return }
    }

    @Test("Bash still asks under confirmWrites — it can write, so it is not a read")
    func bashStillAsks() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Bash", input: ["command": "ls"]), cwd: cwd, policy: .confirmWrites)
        guard case .ask = verdict else { Issue.record("expected ask, got \(verdict)"); return }
    }

    // MARK: - confirmWrites

    /// This is what `--permission-mode acceptEdits` MEANT, made explicit and
    /// bounded: an edit to a file in the directory the run was given.
    @Test("confirmWrites lets an edit inside the run's own directory through")
    func editInsideCwdIsAllowed() {
        for tool in ["Write", "Edit", "MultiEdit"] {
            let verdict = PermissionPolicy.decide(
                request: request(tool: tool, input: ["file_path": "\(cwd)/Sources/app.swift"]),
                cwd: cwd, policy: .confirmWrites)
            #expect(verdict == .allow, "\(tool) inside the tree should not need a question")
        }
    }

    @Test("a notebook edit is read from its own path key, not file_path")
    func notebookEditUsesNotebookPath() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "NotebookEdit", input: ["notebook_path": "\(cwd)/analysis.ipynb"]),
            cwd: cwd, policy: .confirmWrites)
        #expect(verdict == .allow)
    }

    /// The line that `acceptEdits` never drew. A brief that resolves a path
    /// outside the board's directory is a write somewhere the person did not
    /// point Canvas at, and no setting authorises that silently.
    @Test("an edit OUTSIDE the run's directory always asks, whatever the policy says")
    func editOutsideCwdAlwaysAsks() {
        for policy in DispatchPolicy.allCases {
            let verdict = PermissionPolicy.decide(
                request: request(tool: "Write", input: ["file_path": "/Users/me/.ssh/authorized_keys"]),
                cwd: cwd, policy: policy)
            guard case .ask = verdict else {
                Issue.record("\(policy) auto-allowed a write outside the working tree: \(verdict)")
                continue
            }
        }
    }

    /// A neighbouring directory whose name merely starts the same way is not
    /// inside the tree — `/Users/me/repo-secrets` is not under `/Users/me/repo`.
    @Test("a sibling directory with a shared prefix is not inside the tree")
    func siblingPrefixIsNotInside() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Write", input: ["file_path": "/Users/me/repo-secrets/key.pem"]),
            cwd: cwd, policy: .confirmWrites)
        guard case .ask = verdict else {
            Issue.record("a shared path prefix was mistaken for containment")
            return
        }
    }

    /// `..` is how a path inside the tree becomes a path outside it, so the
    /// comparison has to be made on the resolved path rather than the literal.
    @Test("a path that climbs out of the tree with .. is outside it")
    func dotDotEscapesTheTree() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Write", input: ["file_path": "\(cwd)/../elsewhere/app.swift"]),
            cwd: cwd, policy: .confirmWrites)
        guard case .ask = verdict else {
            Issue.record(".. was not resolved before the containment check")
            return
        }
    }

    @Test("an edit with no path at all asks — absence is not proof it is inside")
    func editWithNoPathAsks() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Write", input: ["content": "hi"]),
            cwd: cwd, policy: .confirmWrites)
        guard case .ask = verdict else {
            Issue.record("a write with no file_path was allowed")
            return
        }
    }

    /// Bash is the tool the agent reaches for when it does the real work, and
    /// its reach is the whole machine. `acceptEdits` never covered it and
    /// neither does this.
    @Test("Bash asks under confirmWrites, however harmless the command looks")
    func bashAsksUnderConfirmWrites() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Bash", input: ["command": "ls"]),
            cwd: cwd, policy: .confirmWrites)
        guard case .ask = verdict else {
            Issue.record("Bash was auto-allowed")
            return
        }
    }

    // MARK: - confirmEverything

    @Test("confirmEverything asks about an in-tree edit too — that is what it means")
    func confirmEverythingAsksAboutEdits() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Edit", input: ["file_path": "\(cwd)/app.swift"]),
            cwd: cwd, policy: .confirmEverything)
        guard case .ask = verdict else {
            Issue.record("confirmEverything let something through unasked")
            return
        }
    }

    // MARK: - agentDecides

    @Test("agentDecides allows an in-tree edit outright — it is strictly looser than confirmWrites")
    func agentDecidesAllowsInTreeEdits() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Edit", input: ["file_path": "\(cwd)/app.swift"]),
            cwd: cwd, policy: .agentDecides)
        #expect(verdict == .allow)
    }

    @Test("agentDecides asks about tools that are not known read-only or in-tree edits")
    func agentDecidesAsksAboutOtherTools() {
        for tool in ["Bash", "mcp__linear__save_issue"] {
            let verdict = PermissionPolicy.decide(
                request: request(tool: tool, input: ["command": "git push origin main"]),
                cwd: cwd, policy: .agentDecides)
            #expect(verdict == .ask(reason: nil), "\(tool) should ask the person")
        }
    }

    // MARK: - A grant the person made earlier

    /// "Allow all edits" is the person answering once for the rest of the run.
    /// Canvas has to remember it, because the CLI does: after the suggestion
    /// is accepted the CLI stops asking about in-tree edits altogether, and a
    /// policy that kept asking would be describing a run that is not happening.
    @Test("an accepted allow-all-edits grant covers later in-tree edits, even under confirmEverything")
    func acceptedEditGrantCoversLaterEdits() {
        let verdict = PermissionPolicy.decide(
            request: request(tool: "Write", input: ["file_path": "\(cwd)/second.swift"]),
            cwd: cwd, policy: .confirmEverything, editsGranted: true)
        #expect(verdict == .allow)
    }

    @Test("the grant still does not reach outside the tree, or past the edit tools")
    func acceptedEditGrantIsBounded() {
        let outside = PermissionPolicy.decide(
            request: request(tool: "Write", input: ["file_path": "/etc/hosts"]),
            cwd: cwd, policy: .confirmWrites, editsGranted: true)
        guard case .ask = outside else {
            Issue.record("an edit grant reached outside the working tree")
            return
        }

        let bash = PermissionPolicy.decide(
            request: request(tool: "Bash", input: ["command": "rm -rf /"]),
            cwd: cwd, policy: .confirmWrites, editsGranted: true)
        guard case .ask = bash else {
            Issue.record("an edit grant covered a shell command")
            return
        }
    }
}
