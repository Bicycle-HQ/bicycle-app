import Foundation
import Testing
@testable import Base
@testable import Runtime

// VOI-71's live feed: one short human sentence per interesting event, `nil`
// for everything else. Pure text in, text out — no process, no clock — so
// this suite is a table over REAL lines captured from the two CLIs on
// 2026-08-29 (`claude -p --output-format stream-json --verbose`, and
// `codex exec --json`), with a handful of same-shape lines constructed for
// the tools that probe happened not to call.
//
// The rule the table encodes: a person watching a lookup should be able to
// read the feed aloud. No JSON, no ids, no tool-call plumbing.

@Suite("LookupActivity")
struct LookupActivityTests {

    // MARK: - Claude, `--output-format stream-json`

    /// Captured verbatim. A `Read` of the probe repo's README.
    private static let claudeRead = #"{"type":"assistant","message":{"model":"claude-haiku-4-5-20251001","id":"msg_011CeX2k78BV3fGdLx4nw3Yk","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_01CypjXjkXv89K9UPLSGnh5H","name":"Read","input":{"file_path":"/private/tmp/scratchpad/voi71-probe/README.md"},"caller":{"type":"direct"}}]},"session_id":"bae4d4b3-da4b-4e15-8719-590f80902f07"}"#

    /// Captured verbatim. Until 2026-08-30 this read "Using Bash", which is
    /// the owner's "I can't see what it is doing" in three words: on the
    /// second hand-run a 111-second headless build showed that one line and
    /// nothing else. The command is the news.
    private static let claudeBash = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_01Mv2yfsw1fkhQ2U4WhAvfvp","name":"Bash","input":{"command":"grep -r \"hello\" /private/tmp/scratchpad/voi71-probe --include=\"*\" 2>/dev/null | head -20","description":"Search for hello"}}]},"session_id":"bae4d4b3"}"#

    /// Same shape, from the brief the owner actually spoke ("set up a simple
    /// hello world REST API in Python"). The `cd` is the agent orienting
    /// itself, not work — the reader wants the verb.
    private static let claudeBashCD = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t5","name":"Bash","input":{"command":"cd hello-api && python3 -m venv .venv","description":"Create a virtualenv"}}]}}"#
    private static let claudeBashPlain = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t6","name":"Bash","input":{"command":"ls -la"}}]}}"#
    /// A heredoc is several lines; the pane has one.
    private static let claudeBashHeredoc = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t7","name":"Bash","input":{"command":"cat > app.py <<'PY'\nfrom flask import Flask\nPY"}}]}}"#

    /// The three writes the second hand-run was denied. A write is the whole
    /// point of the work lane, so it says the file, not the tool.
    private static let claudeWrite = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t8","name":"Write","input":{"file_path":"/private/tmp/scratchpad/hello-api/app.py","content":"from flask import Flask\n"}}]}}"#
    private static let claudeEdit = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t9","name":"Edit","input":{"file_path":"/private/tmp/scratchpad/hello-api/app.py","old_string":"a","new_string":"b"}}]}}"#
    private static let claudeMultiEdit = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t10","name":"MultiEdit","input":{"file_path":"/private/tmp/scratchpad/hello-api/app.py","edits":[]}}]}}"#
    private static let claudeNotebookEdit = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t11","name":"NotebookEdit","input":{"notebook_path":"/private/tmp/analysis.ipynb","new_source":"1+1"}}]}}"#

    /// A subagent is the one call that can spend minutes on its own, so what
    /// it was asked matters more than that it was asked.
    private static let claudeTask = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t12","name":"Task","input":{"description":"find the rate limiter","subagent_type":"Explore","prompt":"look for it"}}]}}"#
    private static let claudeAgent = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t13","name":"Agent","input":{"description":"review the diff"}}]}}"#
    private static let claudeMCP = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t14","name":"mcp__gbrain__search","input":{"query":"canvas"}}]}}"#

    /// Captured verbatim: the result of the Read above.
    private static let claudeToolResult = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01CypjXjkXv89K9UPLSGnh5H","type":"tool_result","content":"1\thello\n2\t"}]},"parent_tool_use_id":null,"session_id":"bae4d4b3-da4b-4e15-8719-590f80902f07"}"#

    /// Captured verbatim.
    private static let claudeRateLimit = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1788022800,"rateLimitType":"five_hour"},"uuid":"bf03dbad-239b-4130-93cd-93521ed56d19"}"#

    /// Captured verbatim: the shape that dominates the stream by count.
    private static let claudeSystem = #"{"type":"system","subtype":"thinking_tokens","thinking_tokens":1024,"session_id":"bae4d4b3"}"#

    /// Captured verbatim, trimmed to the fields `LookupRunner.parse` reads.
    /// It is the answer, not activity — the pane shows it as the answer.
    private static let claudeResult = #"{"is_error":false,"subtype":"success","type":"result","session_id":"bae4d4b3","total_cost_usd":0.0821,"structured_output":{"spoken":"The README says hello.","detail":"README.md contains the word hello."}}"#

    /// Captured verbatim: the CLI writes plain diagnostics onto the same
    /// stream. A line that is not JSON at all must be noise, not a crash.
    private static let claudeNoise = "Client.listTools() called but server does not advertise tools capability - returning empty list"

    // Constructed in the captured shape: the probe called neither.
    private static let claudeGrep = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Grep","input":{"pattern":"ProcessRunner","path":"Sources"}}]}}"#
    private static let claudeGlob = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Glob","input":{"pattern":"*.swift"}}]}}"#
    private static let claudeWebFetch = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t3","name":"WebFetch","input":{"url":"https://docs.anthropic.com/en/docs/claude-code/cli-reference","prompt":"flags"}}]}}"#
    private static let claudeWebSearch = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t4","name":"WebSearch","input":{"query":"swift stream json"}}]}}"#
    private static let claudeText = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"I will read the README first. Then I will grep for the word."}]}}"#

    @Test("every Claude event becomes one readable sentence, or nothing", arguments: [
        (claudeRead, "Reading README.md"),
        (claudeBashCD, "Running: python3 -m venv .venv"),
        (claudeBashPlain, "Running: ls -la"),
        (claudeBashHeredoc, "Running: cat > app.py <<'PY'"),
        (claudeWrite, "Writing app.py"),
        (claudeEdit, "Editing app.py"),
        (claudeMultiEdit, "Editing app.py"),
        (claudeNotebookEdit, "Editing analysis.ipynb"),
        (claudeTask, "Delegating: find the rate limiter"),
        (claudeAgent, "Delegating: review the diff"),
        (claudeMCP, "gbrain: search canvas"),
        (claudeGrep, "Searching for 'ProcessRunner'"),
        (claudeGlob, "Listing *.swift"),
        (claudeWebFetch, "Fetching docs.anthropic.com"),
        (claudeWebSearch, "Searching the web for 'swift stream json'"),
        (claudeText, "Thinking: I will read the README first."),
        (claudeToolResult, nil),
        (claudeRateLimit, nil),
        (claudeSystem, nil),
        (claudeResult, nil),
        (claudeNoise, nil),
        ("", nil),
    ] as [(String, String?)])
    func claudeLines(line: String, expected: String?) {
        #expect(LookupActivity.describe(claudeLine: line) == expected)
    }

    @Test("a long command is clamped rather than filling the pane")
    func claudeBashIsClamped() {
        guard let text = LookupActivity.describe(claudeLine: Self.claudeBash) else {
            Issue.record("expected a sentence"); return
        }
        #expect(text.hasPrefix("Running: grep -r \"hello\""))
        #expect(text.count <= "Running: ".count + 80)
    }

    /// A `cd` prefix comes off only when what remains is worth reading. A
    /// command that is nothing BUT a `cd` still has to say something.
    @Test("a bare cd keeps its directory — there is nothing else to say")
    func bareCDIsKept() {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"cd /tmp/hello-api"}}]}}"#
        #expect(LookupActivity.describe(claudeLine: line) == "Running: cd /tmp/hello-api")
    }

    @Test("a long delegation brief is cut shorter than a command — it is a summary already")
    func delegationIsClamped() {
        let long = String(repeating: "look ", count: 40)
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t","name":"Task","input":{"description":"\#(long)"}}]}}"#
        guard let text = LookupActivity.describe(claudeLine: line) else {
            Issue.record("expected a sentence"); return
        }
        #expect(text.hasPrefix("Delegating: "))
        #expect(text.count <= "Delegating: ".count + 60)
    }

    // MARK: - MCP calls, said the way a person would say them

    /// The owner's ruling, 2026-09-07: a row that reads "Using
    /// mcp__claude_ai_Linear__get_project · mcp__claude_ai_Linear__get_project"
    /// is the wire protocol on the card. It should read "Linear: get project
    /// VOI-20" — who was asked, what was asked of them, and about what.
    @Test("an MCP call names the server, the tool in words, and its key argument", arguments: [
        ("mcp__claude_ai_Linear__get_project", ["id": "VOI-20"], "Linear: get project VOI-20"),
        ("mcp__claude_ai_Linear__list_issues", [:], "Linear: list issues"),
        ("mcp__gbrain__search", ["query": "canvas latency"], "gbrain: search canvas latency"),
        ("mcp__gbrain__code_def", ["symbol": "LookupRunner"], "gbrain: code def LookupRunner"),
        ("mcp__plugin_linear_linear__get_issue", ["id": "VOI-28"], "linear: get issue VOI-28"),
        // `id` first, whatever order the keys arrived in.
        ("mcp__gbrain__get_page", ["query": "q", "id": "notes/x"], "gbrain: get page notes/x"),
        // Neither `path` nor `url` is present, so the tool alone speaks.
        ("mcp__gbrain__whoami", ["nickname": "m"], "gbrain: whoami"),
    ] as [(String, [String: String], String)])
    func mcpPhrases(tool: String, input: [String: String], expected: String) {
        #expect(LookupActivity.phrase(tool: tool, input: input) == expected)
    }

    @Test("an MCP argument longer than the card is clipped to forty characters")
    func mcpArgumentIsClipped() {
        let long = String(repeating: "x", count: 120)
        let phrase = LookupActivity.phrase(tool: "mcp__gbrain__search", input: ["query": long])
        #expect(phrase == "gbrain: search " + String(repeating: "x", count: 40))
    }

    /// A built-in tool is untouched by the MCP rule — its phrase is still the
    /// file, the pattern or the command.
    @Test("a built-in tool's phrase is unchanged")
    func builtInPhrasesAreUnchanged() {
        #expect(LookupActivity.phrase(tool: "Read", input: ["file_path": "/x/LookupRunner.swift"])
                    == "Reading LookupRunner.swift")
        #expect(LookupActivity.phrase(tool: "Grep", input: ["pattern": "ProcessRunner"])
                    == "Searching for 'ProcessRunner'")
        #expect(LookupActivity.phrase(tool: "SomethingNew", input: [:]) == "Using SomethingNew")
    }

    // MARK: - Denials, seen as they happen

    /// The whole reason this exists. On the second hand-run all three writes
    /// were denied and the person learned it from an outcome card two minutes
    /// later; the feed said "Using Bash" throughout. A denial is the single
    /// most actionable thing a run can emit, so it is the one `tool_result`
    /// the feed does not treat as noise.
    private static let claudeDenied = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"t8","type":"tool_result","is_error":true,"content":"Claude requested permissions to write to app.py, but you haven't granted it yet."}]},"session_id":"bae4d4b3"}"#
    /// The other wording, and the block-array content shape.
    private static let claudeDeniedBlocks = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"t9","type":"tool_result","content":[{"type":"text","text":"The permission was denied by the user."}]}]}}"#

    @Test("a denied tool call is shown as it happens, not in the card two minutes later")
    func deniedToolResult() {
        #expect(LookupActivity.describe(claudeLine: Self.claudeDenied)
                == "Blocked: Claude requested permissions to write to app.py, but you haven't granted it yet.")
        #expect(LookupActivity.describe(claudeLine: Self.claudeDeniedBlocks)
                == "Blocked: The permission was denied by the user.")
    }

    @Test("the real denial, with its full path, is clamped like every other line")
    func deniedIsClamped() {
        let full = "Claude requested permissions to write to /private/tmp/scratchpad/hello-api/app.py, but you haven't granted it yet."
        let line = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"t","type":"tool_result","content":"\#(full)"}]}}"#
        guard let text = LookupActivity.describe(claudeLine: line) else {
            Issue.record("expected a sentence"); return
        }
        #expect(text.hasPrefix("Blocked: Claude requested permissions to write to"))
        #expect(text.count <= "Blocked: ".count + 80)
    }

    @Test("an ordinary tool result is still noise")
    func ordinaryToolResultStaysQuiet() {
        #expect(LookupActivity.describe(claudeLine: Self.claudeToolResult) == nil)
    }

    @Test("a long assistant sentence is clamped so the pane stays one line")
    func claudeTextIsClamped() {
        let long = String(repeating: "wander ", count: 40) + "and stop."
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"\#(long)"}]}}"#
        guard let text = LookupActivity.describe(claudeLine: line) else {
            Issue.record("expected a sentence"); return
        }
        #expect(text.hasPrefix("Thinking: "))
        #expect(text.count <= "Thinking: ".count + 80)
    }

    @Test("a blocked line is recognisable to the pane without it re-parsing anything")
    func blockedIsRecognisable() {
        #expect(LookupActivity.isBlocked("Blocked: The permission was denied by the user."))
        #expect(!LookupActivity.isBlocked("Running: python3 -m venv .venv"))
        #expect(!LookupActivity.isBlocked(""))
    }

    // MARK: - How much of the feed the pane shows, and when

    /// The second hand-run showed ONE line ("Using Bash") under a COLLAPSED
    /// "What it's doing" for 111 seconds. Both defaults were wrong in the same
    /// direction: a run in progress is exactly when a person wants to see it.
    @Test("five lines is what a running row shows inline — one was not enough to see by")
    func inlineLimit() {
        #expect(LookupActivity.inlineLineLimit == 5)
    }

    @Test("a live feed opens itself, and closes itself when the work finishes")
    func expansionFollowsLiveness() {
        var expansion = LookupActivity.FeedExpansion(live: true)
        #expect(expansion.isOpen, "a run in progress is the whole reason to look")
        expansion.liveChanged(to: false)
        #expect(!expansion.isOpen, "a finished feed left open turns the pane into a log")
    }

    @Test("a feed that was never live starts closed")
    func terminalStartsClosed() {
        #expect(!LookupActivity.FeedExpansion(live: false).isOpen)
    }

    @Test("once the person has had an opinion, Canvas stops having one")
    func personOutranksTheDefault() {
        var opened = LookupActivity.FeedExpansion(live: true)
        opened.personSet(true)
        opened.liveChanged(to: false)
        #expect(opened.isOpen, "they opened it on purpose; finishing is not a reason to shut it")

        var closed = LookupActivity.FeedExpansion(live: true)
        closed.personSet(false)
        #expect(!closed.isOpen)
        closed.liveChanged(to: false)
        #expect(!closed.isOpen)
    }

    // MARK: - Codex, `codex exec --json`

    /// Captured verbatim: a command that failed (`rtk` is not installed).
    private static let codexStarted = #"{"type":"item.started","item":{"id":"item_2","type":"command_execution","command":"/bin/bash -lc 'rtk ls -la && rtk read README.md'","aggregated_output":"","exit_code":null,"status":"in_progress"}}"#
    private static let codexFailed = #"{"type":"item.completed","item":{"id":"item_2","type":"command_execution","command":"/bin/bash -lc 'rtk ls -la && rtk read README.md'","aggregated_output":"/bin/bash: rtk: command not found\n","exit_code":127,"status":"failed"}}"#
    /// Captured verbatim: the retry, with the wrapper quoting the other way.
    private static let codexStartedDoubleQuoted = #"{"type":"item.started","item":{"id":"item_3","type":"command_execution","command":"/bin/bash -lc \"ls -la && sed -n '1,240p' README.md\"","aggregated_output":"","exit_code":null,"status":"in_progress"}}"#
    private static let codexCompleted = #"{"type":"item.completed","item":{"id":"item_3","type":"command_execution","command":"/bin/bash -lc \"ls -la && sed -n '1,240p' README.md\"","aggregated_output":"codeword PELICAN\n","exit_code":0,"status":"completed"}}"#
    /// Captured verbatim: this IS the answer. `CodexRunner` reads it from
    /// the `-o` file, so the feed must not repeat it.
    private static let codexAgentMessage = #"{"type":"item.completed","item":{"id":"item_4","type":"agent_message","text":"{\"spoken\":\"The README says: PELICAN.\",\"detail\":\"codeword PELICAN\"}"}}"#
    private static let codexThreadStarted = #"{"type":"thread.started","thread_id":"01a04d76-2a15-7782-a71e-8314180eed0f"}"#
    private static let codexTurnCompleted = #"{"type":"turn.completed","usage":{"input_tokens":62282,"output_tokens":397}}"#

    @Test("every Codex event becomes one readable sentence, or nothing", arguments: [
        (codexStarted, "Running: rtk ls -la && rtk read README.md"),
        (codexStartedDoubleQuoted, "Running: ls -la && sed -n '1,240p' README.md"),
        (codexFailed, "Command failed: rtk ls -la && rtk read README.md"),
        (codexCompleted, nil),
        (codexAgentMessage, nil),
        (codexThreadStarted, nil),
        (codexTurnCompleted, nil),
        ("not json at all", nil),
    ] as [(String, String?)])
    func codexLines(line: String, expected: String?) {
        #expect(LookupActivity.describe(codexLine: line) == expected)
    }

    // MARK: - Codex, working rather than looking up (VOI-88)

    /// Captured verbatim from the VOI-88 probe (codex-cli 0.149.1,
    /// 2026-09-01). The whole run contained NO `command_execution` at all —
    /// Codex wrote the file through `apply_patch`, not a shell — so a feed
    /// that only knew commands narrated a work run as silence for its entire
    /// duration. A lookup is read-only and can never produce one of these,
    /// so describing them changes nothing about lane 2.
    private static let codexFileChangeStarted = #"{"type":"item.started","item":{"id":"item_2","type":"file_change","changes":[{"path":"/repo/hello.txt","kind":"add"}],"status":"in_progress"}}"#
    private static let codexFileChangeDone = #"{"type":"item.completed","item":{"id":"item_2","type":"file_change","changes":[{"path":"/repo/hello.txt","kind":"add"}],"status":"completed"}}"#
    private static let codexFileEdit = #"{"type":"item.completed","item":{"id":"item_5","type":"file_change","changes":[{"path":"/repo/Sources/App/main.swift","kind":"update"}],"status":"completed"}}"#
    private static let codexFileDelete = #"{"type":"item.completed","item":{"id":"item_6","type":"file_change","changes":[{"path":"/repo/old.txt","kind":"delete"}],"status":"completed"}}"#
    private static let codexFileChangeMany = #"{"type":"item.completed","item":{"id":"item_7","type":"file_change","changes":[{"path":"/repo/a.swift","kind":"update"},{"path":"/repo/b.swift","kind":"update"},{"path":"/repo/c.swift","kind":"add"}],"status":"completed"}}"#

    @Test("a file change says which file, once it has actually happened", arguments: [
        // Only the completed one speaks: an `in_progress` write and the
        // `completed` that follows it are the same edit, and saying it twice
        // makes a two-line feed out of one action.
        (codexFileChangeStarted, nil),
        (codexFileChangeDone, "Wrote hello.txt"),
        (codexFileEdit, "Edited main.swift"),
        (codexFileDelete, "Deleted old.txt"),
        (codexFileChangeMany, "Edited a.swift and 2 more files"),
    ] as [(String, String?)])
    func codexFileChanges(line: String, expected: String?) {
        #expect(LookupActivity.describe(codexLine: line) == expected)
    }

    @Test("a long command is clamped rather than filling the pane")
    func codexCommandIsClamped() {
        let long = String(repeating: "echo hello && ", count: 20) + "true"
        let line = #"{"type":"item.started","item":{"type":"command_execution","command":"/bin/bash -lc '\#(long)'","status":"in_progress"}}"#
        guard let text = LookupActivity.describe(codexLine: line) else {
            Issue.record("expected a sentence"); return
        }
        #expect(text.hasPrefix("Running: "))
        #expect(text.count <= "Running: ".count + 80)
    }
}
