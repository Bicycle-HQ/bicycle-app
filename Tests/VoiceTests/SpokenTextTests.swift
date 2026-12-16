import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import Work

// Everything Canvas says out loud, and everything it puts in the corner of a screen, goes through `SpokenText` first.

@Suite("Ear-friendly text: identifiers")
struct SpokenTextIdentifierTests {

    /// A session id is 36 characters of hex and hyphens.
    @Test("a session UUID becomes 'that session', never 36 characters of hex")
    func uuidIsNotRead() {
        #expect(SpokenText.forSpeech("3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34 finished")
                == "That session finished")
        #expect(SpokenText.forSpeech("The agent on 3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34 wants to write")
                == "The agent on that session wants to write")
    }

    /// The worktree names this project's own agents run under.
    @Test("a long hex id is dropped, and takes its joining hyphen with it")
    func longHexIsDropped() {
        #expect(SpokenText.forSpeech("worktree-agent-aaca071fd3636949c") == "worktree-agent")
    }

    /// The threshold has to be high enough that ordinary words survive it.
    @Test("short hex-looking words are left alone")
    func shortHexWordsSurvive() {
        #expect(SpokenText.forSpeech("deface the added cafe") == "deface the added cafe")
    }
}

@Suite("Ear-friendly text: paths and links")
struct SpokenTextPathTests {

    @Test("an absolute path becomes its last component, spoken as a filename")
    func absolutePathIsReducedToTheFile() {
        #expect(SpokenText.forSpeech(
            "/Users/marmikpandya/canvas-mac/Sources/CanvasCore/SpokenText.swift")
                == "Spoken Text dot swift")
    }

    @Test("a home-relative path is reduced the same way")
    func tildePathIsReducedToTheFile() {
        #expect(SpokenText.forSpeech("~/Library/Caches/FluidAudio/pocket-tts.mlmodelc")
                == "pocket-tts dot mlmodelc")
    }

    @Test("a URL becomes its domain")
    func urlBecomesItsDomain() {
        #expect(SpokenText.forSpeech("Fetching https://docs.anthropic.com/en/api/messages now")
                == "Fetching docs.anthropic.com now")
    }

    @Test("a markdown link keeps its text and drops its URL")
    func markdownLinkKeepsTheText() {
        #expect(SpokenText.forSpeech("see [the upload path](https://github.com/foo/bar) for detail")
                == "see the upload path for detail")
    }
}

@Suite("Ear-friendly text: markdown and code")
struct SpokenTextMarkdownTests {

    @Test("emphasis, headings and bullets are stripped, the words kept")
    func markdownIsStripped() {
        #expect(SpokenText.forSpeech("## **Fixed** the *retry*") == "Fixed the retry")
        #expect(SpokenText.forSpeech("- wired the retry\n- ran the tests")
                == "wired the retry ran the tests")
    }

    @Test("a short inline code span is spoken plainly")
    func shortInlineCodeIsSpoken() {
        #expect(SpokenText.forSpeech("call `warmUp` first") == "call warm up first")
    }

    @Test("a long inline code span is not read out")
    func longInlineCodeIsOmitted() {
        #expect(SpokenText.forSpeech(
            "run `swift test --filter 'SpeechQueueTests' --parallel --enable-code-coverage` now")
                == "run some code now")
    }

    @Test("a fenced code block is named, never read")
    func fencedCodeIsNamed() {
        #expect(SpokenText.forSpeech("Here is the fix:\n```swift\nlet x = 1\n```\nDone.")
                == "Here is the fix: a code block. Done.")
    }
}

@Suite("Ear-friendly text: symbols and run-ons")
struct SpokenTextSymbolTests {

    @Test("arrows, pipes and issue numbers are said, not spelled")
    func badlyReadSymbols() {
        #expect(SpokenText.forSpeech("enqueue -> first sample") == "enqueue to first sample")
        #expect(SpokenText.forSpeech("enqueue → first sample") == "enqueue to first sample")
        #expect(SpokenText.forSpeech("fixes #123") == "fixes number 123")
        #expect(SpokenText.forSpeech("SpokenTextTests|SpeechQueueTests")
                == "Spoken Text Tests or Speech Queue Tests")
    }

    /// The em dash is not a taste call.
    @Test("an em dash becomes a comma, because PocketTTS has no piece for it")
    func emDashBecomesComma() {
        #expect(SpokenText.forSpeech("wants to write app.py — allow?")
                == "wants to write app dot py, allow?")
    }

    @Test("camelCase and snake_case run-ons are split into words")
    func runOnsAreSplit() {
        #expect(SpokenText.forSpeech("dispatchVoiceBrief") == "dispatch voice brief")
        #expect(SpokenText.forSpeech("use gbrain's put_page") == "use gbrain's put page")
        // PascalCase keeps its capitals: it is a proper name, not a sentence.
        #expect(SpokenText.forSpeech("SpeechQueue") == "Speech Queue")
    }
}

@Suite("Ear-friendly text: numbers and units")
struct SpokenTextNumberTests {

    @Test("units and multipliers are spoken as words")
    func unitsAreSpoken() {
        #expect(SpokenText.forSpeech("realtime 1.37x") == "realtime 1.37 times")
        #expect(SpokenText.forSpeech("375ms silent") == "375 milliseconds silent")
        #expect(SpokenText.forSpeech("renderDrift 12-22ms")
                == "render drift 12 to 22 milliseconds")
        #expect(SpokenText.forSpeech("a 939MB download") == "a 939 megabytes download")
    }

    /// The documented form: under a dollar reads as cents, because a lookup costs $0.05 and "zero point zero
    /// five dollars" is not how anybody says it.
    @Test("money is spoken in the unit a person would use")
    func moneyIsSpoken() {
        #expect(SpokenText.forSpeech("that cost $0.05") == "that cost 5 cents")
        #expect(SpokenText.forSpeech("that cost $1") == "that cost 1 dollar")
        #expect(SpokenText.forSpeech("that cost $12.50") == "that cost 12.50 dollars")
        #expect(SpokenText.forSpeech("60% of the runs") == "60 percent of the runs")
    }
}

@Suite("Ear-friendly text: length")
struct SpokenTextLengthTests {

    @Test("speech is cut at a sentence boundary, never mid-paragraph")
    func speechIsCutAtASentence() {
        let paragraph = String(repeating: "This sentence is exactly forty characters. ", count: 12)
        let spoken = SpokenText.forSpeech(paragraph)
        #expect(spoken.count <= SpokenText.speechCharacterLimit)
        #expect(spoken.hasSuffix("."), "cut at a sentence boundary, not mid-word")
    }

    @Test("a notification title gets a much shorter budget than speech")
    func notificationTitleIsShort() {
        let long = "canvas-mac needs an answer about a command it would like to run right now"
        #expect(SpokenText.forNotificationTitle(long).count
                <= SpokenText.notificationTitleCharacterLimit)
        #expect(SpokenText.forNotificationBody(long).count
                <= SpokenText.notificationBodyCharacterLimit)
    }
}

@MainActor
@Suite("Ear-friendly text: what must NOT change")
struct SpokenTextNoFalsePositiveTests {

    /// The filter is on the path of every reply.
    @Test("Canvas's own spoken copy passes through unchanged")
    func ownCopyIsUntouched() {
        for line in [
            PermissionBroker.leftOnBoard,
            PermissionBroker.boardSuffix,
            PermissionBroker.answerHint,
            "That task is complete. I added the result to Canvas.",
            "The session finished. Check the outcome card for the result.",
            "Nobody answered within two minutes, so I told the agent on canvas no.",
            "Three came back. The details are on the board.",
        ] {
            #expect(SpokenText.forSpeech(line) == line, "rewrote copy that was already fine")
        }
    }

    /// `SpeechChunk.beat` is a bare ".", and it is load-bearing: PocketTTS pads a short full sentence into
    /// ~400 ms of silence, which is the pause before an unsolicited announcement.
    @Test("the punctuation beat survives the filter exactly")
    func beatSurvives() {
        #expect(SpokenText.forSpeech(SpeechChunk.beat.text) == SpeechChunk.beat.text)
    }
}

// MARK: - The real corpus

@MainActor
@Suite("Ear-friendly text: real strings from the real builders")
struct SpokenTextRealCorpusTests {

    private func request(tool: String, input: [String: Any]) -> PermissionRequest {
        let object: [String: Any] = [
            "type": "control_request",
            "request_id": "req-1",
            "request": [
                "subtype": "can_use_tool",
                "tool_name": tool,
                "display_name": tool,
                "input": input,
                "description": "",
                "permission_suggestions": [],
                "tool_use_id": "toolu_1",
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: object)
        guard case let .permissionRequest(parsed) =
                AgentProtocol.decode(line: String(decoding: data, as: UTF8.self))
        else { fatalError("fixture does not decode") }
        return parsed
    }

    private func digest(summary: String, blockers: [String] = ["None."]) -> Digest {
        Digest(
            summary: summary,
            changes: ["SpeechQueue.swift: trace every hop"],
            verification: "ran the speech tests",
            nextSteps: ["Nothing pending."],
            blockers: blockers,
            completionStatus: .completed,
            verificationStatus: .verifiedByEvidence,
            evidence: ["Tests/CanvasCoreTests/SpeechQueueTests.swift:41"]
        )
    }

    /// Characters that no engine reads usefully.
    private static let forbidden: [Character] = ["`", "*", "|", "→", "—", "#", "~", "…"]

    @Test("no real spoken string carries a character an ear cannot use")
    func realStringsAreEarSafe() {
        // The board label fell back to the session id — what `AgentSession.singleSessionLabel` returns for a
        // session with no cwd, no name, no pid and no background id.
        let uuidBoard = PermissionBroker.question(
            for: request(tool: "Write",
                         input: ["file_path":
                                    "/Users/marmikpandya/canvas-mac/Sources/CanvasCore/SpokenText.swift"]),
            on: "3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34")

        // A real command from this task, with a path and a pipe in it.
        let piped = PermissionBroker.question(
            for: request(tool: "Bash",
                         input: ["command": "swift test --filter 'SpokenTextTests|SpeechQueueTests'"]),
            on: "canvas-mac")

        // A real MCP tool from this machine's own configuration.
        let mcp = PermissionBroker.question(
            for: request(tool: "mcp__gbrain__put_page", input: [:]),
            on: "worktree-agent-aaca071fd3636949c")

        let instrumented = CompletionAnnouncer.text(for: .ready(digest(summary:
            "Also adds `swift run CanvasMac speak`, the repro: SpeechChunker → SpeechQueue → "
            + "FallbackUtterancePlayer alone, with a --load knob that spawns background "
            + "processes for exactly the duration of the reply.")))!.full

        let blocked = CompletionAnnouncer.text(for: .ready(digest(
            summary: "Instrumented the audio path.",
            blockers: ["PocketTTS fell to realtime 0.62x under two competing CoreML models, "
                       + "with 60 underruns and 6430ms of silence."])))!.full

        // The OS notification a finished headless board posts.
        let plan = SystemNotification.plan(for: SessionNotification(
            sessionLabel: "3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34",
            kind: .completion,
            detail: "Wired `SpokenText` into **every** spoken surface — see "
                  + "/Users/marmikpandya/canvas-mac/Sources/CanvasCore/SpokenText.swift."))!

        let corpus: [(String, String, String)] = [
            ("permission / uuid board", uuidBoard, SpokenText.forSpeech(uuidBoard)),
            ("permission / piped command", piped, SpokenText.forSpeech(piped)),
            ("permission / mcp tool", mcp, SpokenText.forSpeech(mcp)),
            ("completion / digest sentence", instrumented, SpokenText.forSpeech(instrumented)),
            ("completion / blocker", blocked, SpokenText.forSpeech(blocked)),
            ("notification / title", plan.title, SpokenText.forNotificationTitle(plan.title)),
            ("notification / body", plan.body, SpokenText.forNotificationBody(plan.body)),
        ]

        for (label, before, after) in corpus {
            print("── \(label)")
            print("   before: \(before)")
            print("   after:  \(after)")
            for character in Self.forbidden {
                #expect(!after.contains(character),
                        "\(label) still says '\(character)': \(after)")
            }
            #expect(!after.contains("/"), "\(label) still reads a path: \(after)")
            #expect(after.range(of: "[0-9a-f]{12,}", options: .regularExpression) == nil,
                    "\(label) still reads a hex id: \(after)")
        }

        // And the two that matter most, exactly.
        #expect(SpokenText.forSpeech(uuidBoard)
                == "The agent on that session wants to write Spoken Text dot swift, allow? "
                 + "Say yes allow it, or no deny it.")
        #expect(SpokenText.forNotificationTitle(plan.title) == "That session result is ready")
    }
}
