import Foundation
import Testing
@testable import Work

// What a macOS notification says, and which buttons it carries (2026-08-30).
//
// The owner, after the third hand-run: *"when I got the allow one I should
// have seen a notification pop up on the top right corner"* — the same thing
// Claude Code's terminal does, with **Allow** and **Deny** on it, so a
// question can be answered without switching to Canvas.
//
// `UNUserNotificationCenter` needs an app bundle and a granted authorization,
// so the DELIVERY cannot be exercised here at all. The DECISION can: what the
// notification says, which category it belongs to, which actions it offers,
// and what has to travel in its `userInfo` for an action to be routed back to
// the right blocked agent. That decision therefore lives here, in `CanvasCore`,
// and `SystemNotifier` in `CanvasMac` does nothing but hand it to the OS.
@MainActor
@Suite("System notifications")
struct SystemNotificationTests {

    private let cwd = "/Users/me/repo"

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
        guard case let .permissionRequest(parsed) =
                AgentProtocol.decode(line: String(decoding: data, as: UTF8.self))
        else { fatalError("fixture does not decode") }
        return parsed
    }

    private func pending(tool: String = "Bash",
                         input: [String: Any] = ["command": "mkdir -p \"/Users/me/repo/demo python api\""],
                         suggestions: [[String: Any]] = [],
                         requestID: String = "req-1") -> PermissionBroker.Pending {
        let parsed = request(id: requestID, tool: tool, input: input, suggestions: suggestions)
        let source = PermissionBroker.Source(boardName: "canvas-mac", sessionID: "sess-1", cwd: cwd,
                                             briefExcerpt: "build a demo api", token: "tok-1")
        let now = Date()
        return PermissionBroker.Pending(
            request: parsed,
            source: source,
            question: PermissionBroker.question(for: parsed, on: source.boardName),
            writtenQuestion: PermissionBroker.writtenQuestion(for: parsed, on: source.boardName),
            suggestion: parsed.suggestions.first(where: \.grantsEdits),
            askedAt: now,
            expiresAt: now.addingTimeInterval(120)
        )
    }

    // MARK: - A permission question

    @Test("a permission question names the board and the command, and carries Allow and Deny")
    func permissionPlan() {
        let plan = SystemNotification.plan(for: pending())

        #expect(plan.category == .permission)
        #expect(plan.title.contains("canvas-mac"),
                "a banner that does not say which board it is about is a banner you cannot act on")
        #expect(plan.body.contains("mkdir"), "the command is the whole information")
        #expect(plan.actions == [.allow, .deny])
    }

    /// The banner is a surface with BUTTONS. Reading "Say yes allow it, or no
    /// deny it" off a notification that has an Allow button on it is an
    /// instruction to do the wrong thing.
    @Test("the written question drops the spoken answer hint")
    func writtenQuestionHasNoSpokenHint() {
        let plan = SystemNotification.plan(for: pending())
        #expect(!plan.body.contains("Say yes allow it"))
        #expect(!plan.body.contains(PermissionBroker.answerHint))

        let spoken = pending().question
        #expect(spoken.contains(PermissionBroker.answerHint),
                "the SPOKEN one still asks for a phrase — the two surfaces differ deliberately")
    }

    /// Same rule as the pane's third button and the spoken hint's third
    /// answer: offered only when the CLI actually held the grant out.
    @Test("Allow all edits appears only when the agent offered the grant")
    func allowEditsFollowsTheSuggestion() {
        let withGrant = SystemNotification.plan(for: pending(
            tool: "Write", input: ["file_path": "\(cwd)/app.py"],
            suggestions: [["type": "setMode", "mode": "acceptEdits", "destination": "session"]]))
        #expect(withGrant.actions == [.allow, .allowEdits, .deny])

        let without = SystemNotification.plan(for: pending())
        #expect(!without.actions.contains(.allowEdits))
    }

    /// The action arrives back from the OS as a bare identifier string on a
    /// notification. Without the request id in `userInfo` there is nothing to
    /// route it to, and answering the wrong blocked agent is worse than not
    /// answering at all.
    @Test("the request id and the board travel with the notification")
    func userInfoCarriesWhatAnAnswerNeeds() {
        let plan = SystemNotification.plan(for: pending(requestID: "req-42"))
        #expect(plan.userInfo[SystemNotification.requestIDKey] == "req-42")
        #expect(plan.userInfo[SystemNotification.sessionIDKey] == "sess-1")
        #expect(plan.identifier.contains("req-42"),
                "the notification has to be withdrawable once the question is answered elsewhere")
    }

    @Test("every action has a button title a person can read")
    func actionsHaveTitles() {
        #expect(SystemNotification.Action.allow.title == "Allow")
        #expect(SystemNotification.Action.deny.title == "Deny")
        #expect(SystemNotification.Action.allowEdits.title == "Allow all edits")
        for action in SystemNotification.Action.allCases {
            #expect(!action.rawValue.isEmpty)
        }
    }

    // MARK: - Completions and failures

    @Test("a completion and a failure both reach the system, and say which is which")
    func completionAndErrorPlans() {
        let done = SystemNotification.plan(for: SessionNotification(sessionLabel: "canvas-mac", kind: .completion))
        #expect(done?.category == .update)
        #expect(done?.title.contains("canvas-mac") == true)
        #expect(done?.actions.isEmpty == true, "there is nothing to answer")

        let failed = SystemNotification.plan(for: SessionNotification(sessionLabel: "canvas-mac", kind: .error))
        #expect(failed?.category == .update)
        #expect(failed?.body != done?.body, "a failure that reads like a success is worse than silence")
    }

    /// The corner of the screen is the one surface that reaches somebody who
    /// is not looking at Canvas, so "Open Canvas for what it did" is the
    /// worst thing it could say when the digest already has the sentence.
    /// Fourth hand-run (2026-08-31): *"what I would ideally like is one small
    /// sentence: what happened?"*
    @Test("a completion carrying a detail sentence puts it in the body")
    func completionBodyIsTheDigestSentence() {
        let notification = SessionNotification(
            sessionLabel: "canvas-mac", kind: .completion,
            detail: "Added a retry to the upload path."
        )
        #expect(SystemNotification.plan(for: notification)?.body == "Added a retry to the upload path.")
        #expect(SystemNotification.plan(for: notification)?.title.contains("canvas-mac") == true,
                "the label still names which board it was")
    }

    @Test("a completion with no detail keeps the copy that points at the app")
    func completionWithoutDetailFallsBack() {
        let notification = SessionNotification(sessionLabel: "canvas-mac", kind: .completion)
        #expect(SystemNotification.plan(for: notification)?.body
                == "The work you sent came back. Open Bicycle for what it did.")
    }

    /// The in-app record of a question exists to raise Canvas's OWN banner —
    /// the OS one was already posted from `PermissionBroker.onAsked`, with the
    /// buttons on it. Two banners for one question is the noise that teaches a
    /// person to stop reading them.
    @Test("a permission question's in-app record raises no second OS banner")
    func permissionKindIsNotASystemNotification() {
        #expect(SystemNotification.plan(for: SessionNotification(sessionLabel: "x", kind: .permission)) == nil)
    }

    // MARK: - Whether the OS may draw it while Canvas is frontmost

    /// 2026-08-31. The owner was working IN Canvas when an agent blocked on a
    /// question, and no banner appeared anywhere: the delegate suppressed the
    /// OS one because Canvas was frontmost, and Canvas had no in-app banner
    /// for a question at all. The suppression rule was written for a
    /// completion, where a second copy in the corner is genuinely noise. A
    /// question is not a report — something is STOPPED until it is answered,
    /// and a missed one costs two minutes and then a denial.
    @Test("a question is drawn even when Canvas is frontmost")
    func permissionAlwaysShowsWhileActive() {
        #expect(SystemNotification.presentationWhenActive(category: .permission) == .alwaysShow)
    }

    /// And the rule that was right stays: nothing is blocked on a completion,
    /// and the in-app banner is already saying it.
    @Test("an update is still suppressed when Canvas is frontmost")
    func updateIsSuppressedWhileActive() {
        #expect(SystemNotification.presentationWhenActive(category: .update) == .suppress)
    }
}
