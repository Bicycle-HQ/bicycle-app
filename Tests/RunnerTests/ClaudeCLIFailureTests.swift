import Foundation
import Testing

@testable import Work

/// The reason a `claude -p` run failed is not always on stderr.
struct ClaudeCLIFailureTests {

    private func data(_ text: String) -> Data { Data(text.utf8) }

    @Test("stderr wins when the process actually wrote one")
    func stderrPreferred() {
        let reason = ClaudeCLIFailure.reason(
            stdout: data("{\"type\":\"result\",\"subtype\":\"error_max_budget_usd\"}"),
            stderr: data("  claude: command not understood\n"),
            status: 1
        )
        #expect(reason == "claude: command not understood")
    }

    @Test("an empty stderr falls through to the envelope's subtype and errors")
    func budgetEnvelope() {
        let envelope = """
        {"type":"result","subtype":"error_max_budget_usd","is_error":true,\
        "errors":["Reached maximum budget ($0.25)"],"terminal_reason":"budget_exhausted"}
        """
        let failure = ClaudeCLIFailure.describe(stdout: data(envelope), stderr: Data(), status: 1)
        #expect(failure.subtype == "error_max_budget_usd")
        #expect(failure.reason == "error_max_budget_usd — Reached maximum budget ($0.25)")
    }

    @Test("an envelope with a string result and no errors array uses the result")
    func resultString() {
        let envelope = "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"result\":\"the model refused\"}"
        #expect(ClaudeCLIFailure.reason(stdout: data(envelope), stderr: Data(), status: 1)
                == "error_during_execution — the model refused")
    }

    @Test("stdout that is not JSON is reported as a snippet, capped at 300 characters")
    func nonJSONStdout() {
        let long = String(repeating: "x", count: 400)
        let reason = ClaudeCLIFailure.reason(stdout: data(long), stderr: Data(), status: 1)
        #expect(reason.count == 300)
        #expect(reason == String(repeating: "x", count: 300))
    }

    @Test("both streams empty says so rather than reporting nothing")
    func bothEmpty() {
        let failure = ClaudeCLIFailure.describe(stdout: Data(), stderr: Data(), status: 1)
        #expect(failure.subtype == nil)
        #expect(failure.reason == "no output")
    }
}
