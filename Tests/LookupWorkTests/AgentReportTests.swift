import Foundation
import Testing
@testable import Base
@testable import Work

// VOI-231 T2: every harness is asked for a report (notice, claims, changes,
// consent); the answer carries it; a run's result becomes a `Decide.Report`;
// the latest reports per board are kept for "what did it change and why".

private func request(_ verb: HarnessID = .claude) -> LookupRequest {
    LookupRequest(runID: UUID(), brief: "fix the build", cwd: FileManager.default.temporaryDirectory.path,
                         parentSessionID: nil, verb: verb)
}

private func properties(_ schema: String) throws -> [String: Any] {
    let root = try #require(try JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any])
    return try #require(root["properties"] as? [String: Any])
}

@Suite("Agent report: schema and prompts")
struct AgentReportSchemaTests {
    @Test func claudeSchemaAsksForTheReport() throws {
        let props = try properties(LookupRunner.schemaJSON)
        for key in ["notice", "claims", "changes", "consent"] {
            #expect(props[key] != nil, "schema lacks \(key)")
        }
        let consent = try #require(props["consent"] as? [String: Any])
        let consentProps = try #require(consent["properties"] as? [String: Any])
        let effect = try #require(consentProps["effect"] as? [String: Any])
        #expect(effect["enum"] as? [String] == ["send", "pay", "delete", "publish", "other"])
        let changes = try #require(props["changes"] as? [String: Any])
        let item = try #require(changes["items"] as? [String: Any])
        #expect(Set(item["required"] as? [String] ?? []) == ["target", "why"])
        // Old answers stay valid: only spoken and detail are required.
        let root = try #require(try JSONSerialization.jsonObject(with: Data(LookupRunner.schemaJSON.utf8)) as? [String: Any])
        #expect(Set(root["required"] as? [String] ?? []) == ["spoken", "detail"])
    }

    @Test func codexSchemaCarriesTheReportFields() throws {
        let props = try properties(CodexRunner.outputSchemaJSON)
        for key in ["notice", "claims", "changes", "consent"] {
            #expect(props[key] != nil, "codex schema lacks \(key)")
        }
    }

    @Test func everyHarnessPromptAsksForTheReport() {
        let prompts = [
            LookupRunner.prompt(for: request()),
            CodexRunner.prompt(for: request(.codex)),
            ExternalHarnessRunner.prompt(request(.opencode), kind: .opencode),
        ]
        for prompt in prompts {
            #expect(prompt.contains("`notice`"))
            #expect(prompt.contains("`claims`"))
            #expect(prompt.contains("`changes`"))
            #expect(prompt.contains("`consent`"))
            #expect(prompt.contains(LookupRunner.reportRules))
        }
    }
}

@Suite("Agent report: decoding")
struct AgentReportDecodingTests {
    private func decode(_ payload: [String: Any]) throws -> LookupAnswer {
        try LookupRunner.answer(from: payload, costUSD: nil, sessionID: nil).get()
    }

    @Test func answerDecodesTheReport() throws {
        let answer = try decode([
            "spoken": "I fixed the build. It was a missing import.",
            "detail": "Added import Foundation to A.swift.",
            "notice": "The build is fixed.",
            "claims": [["text": "The import was missing", "source": "/repo/A.swift"], ["text": "No other file broke"]],
            "changes": [["target": "/repo/A.swift", "why": "add the missing import"]],
            "consent": ["effect": "delete", "question": "Shall I delete the old branch?"],
        ])
        #expect(answer.spoken == "I fixed the build. It was a missing import.")
        #expect(answer.report.notice == "The build is fixed.")
        #expect(answer.report.claims == [Decide.Claim(text: "The import was missing", source: "/repo/A.swift"),
                                         Decide.Claim(text: "No other file broke")])
        #expect(answer.report.changes == [.init(target: "/repo/A.swift", why: "add the missing import")])
        #expect(answer.report.consent == Decide.ConsentRequest(effect: .delete, question: "Shall I delete the old branch?"))
    }

    @Test func answerWithoutTheReportStillDecodes() throws {
        let answer = try decode(["spoken": "Three tickets are open.", "detail": "VOI-1, VOI-2, VOI-3."])
        #expect(answer.spoken == "Three tickets are open.")
        #expect(answer.report == .empty)
    }

    @Test func consentOtherNamesItsAction_andNullsAreAbsence() throws {
        let other = try decode(["spoken": "a", "detail": "b",
                                "consent": ["effect": "other", "action": "force-push to main", "question": "Force-push?"]])
        #expect(other.report.consent == Decide.ConsentRequest(effect: .other("force-push to main"), question: "Force-push?"))
        let noQuestion = try decode(["spoken": "a", "detail": "b", "consent": ["effect": "send"]])
        #expect(noQuestion.report.consent == nil)
        let nulls = try decode(["spoken": "a", "detail": "b", "notice": NSNull(), "claims": NSNull(),
                                "changes": NSNull(), "consent": NSNull()])
        #expect(nulls.report == .empty)
    }

    @Test func codexParseDecodesTheReport() throws {
        let json = """
        {"spoken":"Sent.","detail":"d","notice":"I drafted the email.","claims":[{"text":"x","source":null}],
         "changes":[{"target":"https://mail.example.com/draft/1","why":"the draft"}],
         "consent":{"effect":"send","action":null,"question":"Send it now?"}}
        """
        let answer = try CodexRunner.parse(Data(json.utf8)).get()
        #expect(answer.report.notice == "I drafted the email.")
        #expect(answer.report.claims == [Decide.Claim(text: "x")])
        #expect(answer.report.consent == Decide.ConsentRequest(effect: .send, question: "Send it now?"))
    }

    @Test func externalParseReadsFencedJSON() throws {
        let text = "```json\n{\"spoken\":\"Done.\",\"detail\":\"d\",\"notice\":\"I renamed it.\"}\n```"
        let answer = try ExternalHarnessRunner.parse(text: text, sessionID: "s1").get()
        #expect(answer.report.notice == "I renamed it.")
        #expect(answer.sessionID == "s1")
    }

    @Test func externalParseFindsJSONInsideProse() throws {
        let text = "Here is the result:\n{\"spoken\":\"Done.\",\"detail\":\"d\"}\nThanks."
        let answer = try ExternalHarnessRunner.parse(text: text, sessionID: nil).get()
        #expect(answer.spoken == "Done.")
    }

    @Test func externalParseFallsBackToProse() throws {
        let text = "I updated the README. It now lists the build steps."
        let answer = try ExternalHarnessRunner.parse(text: text, sessionID: nil).get()
        #expect(answer.spoken == "I updated the README.")
        #expect(answer.detail == text)
        #expect(answer.report == .empty)
    }
}

@Suite("Agent report: first-sentence fallback")
struct FirstSentenceTests {
    @Test func cutsAtTheFirstSentenceEnd() {
        #expect(ReportBuilder.firstSentence("It works. Second sentence.") == "It works.")
        #expect(ReportBuilder.firstSentence("Is it done? Yes.") == "Is it done?")
    }

    @Test func skipsAbbreviations() {
        #expect(ReportBuilder.firstSentence("Use a queue, e.g. a ring buffer. Then more.")
                == "Use a queue, e.g. a ring buffer.")
        #expect(ReportBuilder.firstSentence("That is, i.e. the cache, Dr. Who said so. Next.")
                == "That is, i.e. the cache, Dr. Who said so.")
        #expect(ReportBuilder.firstSentence("Version 3.5 is out. Next.") == "Version 3.5 is out.")
    }

    @Test func fileNamesStillEndASentence() {
        #expect(ReportBuilder.firstSentence("I edited AppModel.swift. Then I built it.") == "I edited AppModel.swift.")
    }

    @Test func textWithNoPeriodIsWhole() {
        #expect(ReportBuilder.firstSentence("  no period here  ") == "no period here")
        #expect(ReportBuilder.firstSentence("first line\nsecond line") == "first line")
        #expect(ReportBuilder.firstSentence("   ") == "")
    }
}

@Suite("Agent report: building the report")
struct ReportBuilderTests {
    private let task = UUID()

    @Test func agentThatIgnoredTheFormatGetsItsFirstSentence() {
        let answer = LookupAnswer(spoken: "Found three tickets. They are open.", detail: "VOI-1, 2, 3")
        let report = ReportBuilder.report(task: task, answer: answer)
        #expect(report.notice == "Found three tickets.")
        #expect(report.claims.isEmpty)
        #expect(report.changes.isEmpty)
        #expect(report.outcome == .finished)
        #expect(report.task == task)
        #expect(report.consent == nil)
    }

    @Test func reportCarriesTheAgentsFields() {
        let fields = LookupRunner.ReportFields(
            notice: "The build is fixed.",
            claims: [Decide.Claim(text: "missing import", source: "/repo/A.swift")],
            changes: [.init(target: "/repo/A.swift", why: "import"),
                      .init(target: "https://example.com/pr/1", why: "opened a PR"),
                      .init(target: "island-7", why: "added a note"),
                      .init(target: "Sources/B.swift", why: "renamed"),
                      .init(target: "  ", why: "nothing")],
            consent: Decide.ConsentRequest(effect: .publish, question: "Publish it?"))
        let answer = LookupAnswer(spoken: "Fixed it.", detail: "d", report: fields)
        let report = ReportBuilder.report(task: task, answer: answer,
                                          resolve: { $0 == "island-7" ? Address(surface: "island-7") : nil })
        #expect(report.notice == "The build is fixed.")
        #expect(report.claims == fields.claims)
        #expect(report.changes == [
            .init(address: .file("/repo/A.swift"), why: "import"),
            .init(address: .url("https://example.com/pr/1"), why: "opened a PR"),
            .init(address: Address(surface: "island-7"), why: "added a note"),
            .init(address: .file("Sources/B.swift"), why: "renamed"),
        ])
        #expect(report.consent == fields.consent)
    }

    @Test func fileAndURLAddressesReadBack() {
        #expect(Address.file("/a/b.swift").filePath == "/a/b.swift")
        #expect(Address.url("https://x.y").url == "https://x.y")
        #expect(Address.file("/a").url == nil)
        #expect(Address(surface: "island-1").filePath == nil)
    }

    @Test func failedRunReportsItsFailureLine() {
        let report = ReportBuilder.failed(task: task, notice: "The background task for “x” failed: it timed out.")
        #expect(report.outcome == .failed)
        #expect(report.notice == "The background task for “x” failed: it timed out.")
        #expect(report.claims.isEmpty && report.changes.isEmpty)
        // 04558b94: failures are spoken in plain words, without the brief or reason.
        #expect(ReportBuilder.failureNotice(brief: "x", reason: "it timed out") == SpokenFailure.agentStopped)
    }
}

@Suite("Agent report: store")
struct ReportStoreTests {
    @Test func newestFirstPerBoard() {
        let store = ReportStore()
        let a = UUID(), b = UUID()
        store.record(Decide.Report(task: nil, notice: "one"), board: a)
        store.record(Decide.Report(task: nil, notice: "two"), board: a)
        store.record(Decide.Report(task: nil, notice: "other"), board: b)
        #expect(store.reports(board: a).map(\.notice) == ["two", "one"])
        #expect(store.latest(board: b)?.notice == "other")
        #expect(store.reports(board: UUID()).isEmpty)
    }

    @Test func capped() {
        let store = ReportStore(cap: 3)
        let board = UUID()
        for index in 1...5 { store.record(Decide.Report(task: nil, notice: "\(index)"), board: board) }
        #expect(store.reports(board: board).map(\.notice) == ["5", "4", "3"])
        #expect(ReportStore.defaultCap == 20)
    }

    @Test func heldForAJobIsTakenOnce() {
        let store = ReportStore()
        let job = UUID()
        store.hold(Decide.Report(task: nil, notice: "held"), forJob: job, typed: true)
        let taken = store.takeHeld(job: job)
        #expect(taken?.report.notice == "held")
        #expect(taken?.typed == true)
        #expect(store.takeHeld(job: job) == nil)
    }
}
