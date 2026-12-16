import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import Work

/// The hold-back stage between the model's deltas and word-by-word speech.
struct SpeechHoldBackTests {

    // MARK: - Helpers

    /// Feeds `text` in the given piece sizes and returns every emitted piece, the flush tail included.
    private static func pieces(of text: String, sizes: [Int]? = nil) -> [String] {
        var stage = SpeechHoldBack()
        var out: [String] = []
        var rest = Substring(text)
        var index = 0
        while !rest.isEmpty {
            let size = sizes.map { $0[index % $0.count] } ?? rest.count
            index += 1
            let piece = rest.prefix(max(1, size))
            rest = rest.dropFirst(piece.count)
            out += stage.accept(String(piece))
        }
        if let tail = stage.flush() { out.append(tail) }
        return out
    }

    private static func charByChar(_ text: String) -> [String] {
        pieces(of: text, sizes: [1])
    }

    private static func spoken(_ pieces: [String]) -> String {
        pieces.map { SpokenText.filtered($0, limit: .max) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func squeezed(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    /// Deterministic splitter so a failure names a seed that reproduces it.
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func randomSizes(seed: UInt64, count: Int, maximum: Int) -> [Int] {
        var rng = SplitMix64(state: seed)
        return (0..<max(1, count)).map { _ in Int(rng.next() % UInt64(maximum)) + 1 }
    }

    // MARK: - Property: word pieces say what the whole reply says

    @MainActor
    private static func fixtures() -> [String] {
        var out = [
            // SpokenTextTests inputs.
            "3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34 finished",
            "The agent on 3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34 wants to write",
            "worktree-agent-aaca071fd3636949c",
            "deface the added cafe",
            "/Users/marmikpandya/canvas-mac/Sources/CanvasCore/SpokenText.swift",
            "~/Library/Caches/FluidAudio/pocket-tts.mlmodelc",
            "Fetching https://docs.anthropic.com/en/api/messages now",
            "see [the upload path](https://github.com/foo/bar) for detail",
            "## **Fixed** the *retry*",
            "- wired the retry\n- ran the tests",
            "call `warmUp` first",
            "run `swift test --filter 'SpeechQueueTests' --parallel --enable-code-coverage` now",
            "Here is the fix:\n```swift\nlet x = 1\n```\nDone.",
            "enqueue -> first sample",
            "enqueue → first sample",
            "fixes #123",
            "SpokenTextTests|SpeechQueueTests",
            "wants to write app.py — allow?",
            "dispatchVoiceBrief",
            "use gbrain's put_page",
            "SpeechQueue",
            "realtime 1.37x",
            "375ms silent",
            "renderDrift 12-22ms",
            "a 939MB download",
            "that cost $0.05",
            "that cost $1",
            "that cost $12.50",
            "60% of the runs",
            String(repeating: "This sentence is exactly forty characters. ", count: 12),
            "canvas-mac needs an answer about a command it would like to run right now",
            // SpokenTextNoFalsePositiveTests.
            PermissionBroker.leftOnBoard,
            PermissionBroker.boardSuffix,
            PermissionBroker.answerHint,
            "That task is complete. I added the result to Canvas.",
            "The session finished. Check the outcome card for the result.",
            "Nobody answered within two minutes, so I told the agent on canvas no.",
            "Three came back. The details are on the board.",
            SpeechChunk.beat.text,
            // ToolMarkupTests inputs.
            "Sure, checking now.</function>",
            "Checking. <invoke name=\"look_up\"><parameter name=\"query\">weather in Pune</parameter></invoke> Back soon.",
            "a < b and b > c",
            "use <br> here",
            "x<y",
            "the <function> of a",
            "Done.</func",
            "I've sent that.</function>",
            "Looking. <invoke name=\"look_up\"></invoke>",
            // SpeechChunkerTests' heard reply.
            "The last thing we did was launch Canvas with `CANVAS_TRACE=1` so I could read your voice "
                + "timings afterward. You had a couple of turns with the push-to-talk button — your second "
                + "turn gave us real measurements: 676 ms for ASR, 1,377 ms for the LLM round-trip, and 511 "
                + "ms for synthesis and audio out, totaling 2,564 ms from when you stopped speaking to first audio.",
            // Spans and units split by spaces, which only the hold-back keeps whole.
            "It took 375 ms and 60 % of a 939 MB download.",
            "Both **bold phrase here** and __double under__ and _single under_ and *one star* read plainly.",
            "Open [the long link text here](https://example.com/a/b?c=d) and ![alt text](x.png) now.",
            "Commit a85e2d9f1234abcd landed.",
            "| Name | Value |\n|---|---|\n| alpha | 1 |\n| beta | 2 |\nThat is the table.",
        ]
        out += Self.realCorpus()
        return out
    }

    /// The same builders `SpokenTextRealCorpusTests` calls.
    @MainActor
    private static func realCorpus() -> [String] {
        func request(tool: String, input: [String: Any]) -> PermissionRequest {
            let object: [String: Any] = [
                "type": "control_request",
                "request_id": "req-1",
                "request": [
                    "subtype": "can_use_tool", "tool_name": tool, "display_name": tool,
                    "input": input, "description": "", "permission_suggestions": [],
                    "tool_use_id": "toolu_1",
                ],
            ]
            let data = try! JSONSerialization.data(withJSONObject: object)
            guard case let .permissionRequest(parsed) =
                    AgentProtocol.decode(line: String(decoding: data, as: UTF8.self))
            else { fatalError("fixture does not decode") }
            return parsed
        }
        func digest(summary: String, blockers: [String] = ["None."]) -> Digest {
            Digest(summary: summary, changes: ["SpeechQueue.swift: trace every hop"],
                   verification: "ran the speech tests", nextSteps: ["Nothing pending."],
                   blockers: blockers, completionStatus: .completed,
                   verificationStatus: .verifiedByEvidence,
                   evidence: ["Tests/CanvasCoreTests/SpeechQueueTests.swift:41"])
        }
        let uuidBoard = PermissionBroker.question(
            for: request(tool: "Write", input: ["file_path":
                "/Users/marmikpandya/canvas-mac/Sources/CanvasCore/SpokenText.swift"]),
            on: "3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34")
        let piped = PermissionBroker.question(
            for: request(tool: "Bash", input: ["command": "swift test --filter 'SpokenTextTests|SpeechQueueTests'"]),
            on: "canvas-mac")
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
        let plan = SystemNotification.plan(for: SessionNotification(
            sessionLabel: "3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34",
            kind: .completion,
            detail: "Wired `SpokenText` into **every** spoken surface — see "
                  + "/Users/marmikpandya/canvas-mac/Sources/CanvasCore/SpokenText.swift."))!
        return [uuidBoard, piped, mcp, instrumented, blocked, plan.title, plan.body]
    }

    @MainActor
    @Test("streamed word pieces, filtered one by one, say what the whole reply says")
    func wordPiecesMatchTheWholeReply() {
        var divergences: [String] = []
        let fixtures = Self.fixtures()
        #expect(fixtures.count >= 60)
        for fixture in fixtures {
            let expected = Self.squeezed(
                SpokenText.filtered(SpeechChunker.speakableText(fixture), limit: .max))
            var splits: [[Int]] = [[1]]
            for seed in UInt64(1)...UInt64(40) {
                splits.append(Self.randomSizes(seed: seed &* 7919, count: fixture.count, maximum: 9))
            }
            for sizes in splits {
                let got = Self.spoken(Self.pieces(of: fixture, sizes: sizes))
                if Self.squeezed(got) != expected {
                    divergences.append("\(fixture.debugDescription)\n  whole:  \(expected)\n  pieces: \(Self.squeezed(got))")
                    break
                }
            }
        }
        for line in divergences { print("DIVERGENCE", line) }
        #expect(divergences.isEmpty, "\(divergences.count) fixtures diverge")
    }

    // MARK: - Inline code

    @Test("inline code of 5 characters leaves as one piece")
    func inlineCodeFive() {
        #expect(Self.charByChar("use `abcde` here ") == ["use", "`abcde`", "here"])
    }

    @Test("inline code of exactly 24 characters leaves whole and is spoken")
    func inlineCodeTwentyFour() {
        let inner = String(repeating: "a", count: SpokenText.maxSpokenInlineCode)
        let out = Self.charByChar("use `\(inner)` here ")
        #expect(out == ["use", "`\(inner)`", "here"])
        #expect(Self.spoken(out) == "use \(inner) here")
    }

    @Test("inline code of 25 characters is named the moment the 25th arrives")
    func inlineCodeTwentyFive() {
        var stage = SpeechHoldBack()
        let inner = String(repeating: "b", count: SpokenText.maxSpokenInlineCode + 1)
        var out = stage.accept("run `" + String(inner.dropLast()))
        #expect(out == ["run"], "nothing past the word may leave before the span decides: \(out)")
        out = stage.accept(String(inner.last!))
        #expect(out == [SpokenText.longInlineCodeSpoken], "got \(out)")
        #expect(stage.accept("` now ") == ["now"])
    }

    @Test("inline code of 80 characters with spaces is named and swallowed")
    func inlineCodeEighty() {
        let inner = String(String(repeating: "swift test --filter x ", count: 4).prefix(80))
        let out = Self.charByChar("run `\(inner)` now ")
        #expect(out == ["run", SpokenText.longInlineCodeSpoken, "now"], "got \(out)")
    }

    // MARK: - Fences, emphasis, links, tool markup

    @Test("a fenced block across several words is named once and never read")
    func fencedBlock() {
        let out = Self.charByChar("Here is the fix:\n```swift\nlet x = 1\nlet y = 2\n```\nDone.")
        #expect(out == ["Here", "is", "the", "fix:", SpokenText.fencedCodeSpoken, "Done."], "got \(out)")
    }

    @Test("a bold phrase is held until its closing marker")
    func boldPhrase() {
        var stage = SpeechHoldBack()
        #expect(stage.accept("say **bold phr") == ["say"])
        #expect(stage.accept("ase** after ") == ["**bold phrase**", "after"])
        #expect(Self.spoken(["**bold phrase**"]) == "bold phrase")
    }

    @Test("a markdown link is held from [ to ) and a bare bracket is not")
    func markdownLink() {
        let out = Self.charByChar("see [link text](https://x.y/z) now ")
        #expect(out == ["see", "[link text](https://x.y/z)", "now"], "got \(out)")
        #expect(Self.spoken(out) == "see link text now")
        #expect(Self.charByChar("see [1] now ") == ["see", "[1]", "now"])
    }

    @Test("a tool-markup tag is removed with its content")
    func toolMarkup() {
        let out = Self.charByChar("before <invoke name=\"look_up\"><parameter name=\"q\">x y</parameter></invoke> after ")
        #expect(out == ["before", "after"], "got \(out)")
    }

    @Test("a path and a UUID inside prose are spoken the way the whole filter says them")
    func pathAndUUID() {
        let text = "open /Users/a/b/File.swift for 3f2b9c4e-8a71-4d55-b0e2-6c1d9f8a7b34 now "
        #expect(Self.spoken(Self.charByChar(text)) == "open File dot swift for that session now")
    }

    @Test("a list number after a sentence end goes out with its item, so the filter drops it")
    func listNumberAfterSentence() {
        let out = Self.charByChar("Done. 1. First item ")
        #expect(out == ["Done.", "1. First", "item"], "got \(out)")
        #expect(Self.spoken(out) == "Done. First item")
    }

    @Test("a number waits one word so a unit after a space is read with it")
    func numberAndUnit() {
        #expect(Self.charByChar("took 375 ms today ") == ["took", "375 ms", "today"])
        #expect(Self.charByChar("took 375 files ") == ["took", "375", "files"])
    }

    // MARK: - End of reply and caps

    @Test("an unclosed ** at the end of the reply is released as plain text")
    func unclosedBold() {
        var stage = SpeechHoldBack()
        #expect(stage.accept("that is **very much ") == ["that", "is"])
        #expect(stage.flush() == "**very much")
        #expect(Self.spoken(["**very much"]) == "very much")
    }

    @Test("an unclosed backtick at the end of the reply is released as plain text")
    func unclosedBacktick() {
        var stage = SpeechHoldBack()
        #expect(stage.accept("call `foo ") == ["call"])
        #expect(stage.flush() == "`foo")
    }

    @Test("an emphasis that never closes is released once it passes its cap")
    func emphasisCap() {
        let words = String(repeating: "word ", count: 20)   // 100 characters
        var stage = SpeechHoldBack()
        let out = stage.accept("**" + words)
        #expect(!out.isEmpty, "the cap must release held text before the reply ends")
        #expect(out.first == "**word")
        #expect(out.dropFirst().allSatisfy { $0 == "word" }, "got \(out)")
    }

    @Test("a link that never closes is released once it passes its cap")
    func linkCap() {
        let words = String(repeating: "word ", count: 50)   // 250 characters
        var stage = SpeechHoldBack()
        let out = stage.accept("[" + words)
        #expect(!out.isEmpty, "the cap must release held text before the reply ends")
        #expect(out.first == "[word")
    }

    @Test("a plain sentence leaves word by word, each as soon as its space arrives")
    func plainSentenceHasNoDelay() {
        var stage = SpeechHoldBack()
        let text = "The quick brown fox jumps over the lazy dog."
        var emitted: [String] = []
        for character in text {
            let out = stage.accept(String(character))
            if character == " " {
                #expect(out.count == 1, "a word must leave with the space after it, got \(out)")
            } else {
                #expect(out.isEmpty, "nothing may leave mid-word, got \(out)")
            }
            emitted += out
        }
        #expect(emitted == ["The", "quick", "brown", "fox", "jumps", "over", "the", "lazy"])
        #expect(stage.flush() == "dog.")
    }

    // MARK: - Wiring

    @Test("the Bicycle engine on adaptive now streams words through the hold-back")
    func bicycleAdaptiveStreamsWords() {
        var chunker = SpeechChunker(settings: VoiceTuningSettings(
            firstChunkCharacters: 40, ttsEngine: .bicycle, speechGranularity: .adaptive))
        let out = chunker.accept("Run `warm up` then stop. Next")
        #expect(out.map(\.text) == ["Run", "`warm up`", "then", "stop."], "got \(out.map(\.text))")
        #expect(out.map(\.isMidSentence) == [true, true, true, false])
        #expect(chunker.flush()?.text == "Next")
    }

    @Test("an explicit word setting also gets the hold-back")
    func explicitWordGetsHoldBack() {
        var chunker = SpeechChunker(settings: VoiceTuningSettings(
            firstChunkCharacters: 40, ttsEngine: .system, speechGranularity: .word))
        #expect(chunker.accept("see **bold text** now ").map(\.text) == ["see", "**bold text**", "now"])
    }

    @Test("token and sentence granularity on Bicycle are unchanged")
    func bicycleTokenAndSentenceUnchanged() {
        var token = SpeechChunker(settings: VoiceTuningSettings(
            firstChunkCharacters: 40, ttsEngine: .bicycle, speechGranularity: .token))
        #expect(token.accept("say **bo").map(\.text) == ["say **bo"])
        var sentence = SpeechChunker(settings: VoiceTuningSettings(
            firstChunkCharacters: 40, ttsEngine: .bicycle, speechGranularity: .sentence))
        #expect(sentence.accept("The last thing we did was launch Canvas").isEmpty)
    }
}
