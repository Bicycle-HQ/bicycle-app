import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work

/// Parsing the model's response while it is still being written, so `SpeechChunker` can start speaking the
/// first sentence before the last one exists.
struct VoiceStreamTests {

    @Test("Chat Completions closes text before a tool call so speech flushes without waiting")
    func chatCompletionsTextBlockEndsBeforeToolCall() async throws {
        let raw = #"""
        data: {"choices":[{"delta":{"content":"I will draw this."}}]}
        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"draw","arguments":"{\"operations\":[]}"}}]},"finish_reason":"tool_calls"}]}
        data: [DONE]
        """#
        var events: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: Self.lineStream(raw), wireFormat: .openAIChatCompletions) {
            events.append(event)
        }
        // The call is named as soon as its first fragment arrives, ahead of the text block's end.
        #expect(events == [
            .text("I will draw this."),
            .toolCallStarted(name: "draw"),
            .textBlockEnded,
            .toolCall(name: "draw", json: "{\"operations\":[]}"),
            .finished(stopReason: "tool_calls")
        ])
    }

    // MARK: - Fixture plumbing

    enum FixtureError: Error { case notFound(String) }

    /// Walks up from this file to the repo root (marked by `Package.swift`) and reads
    /// `Tests/Fixtures/sse/<name>.txt`.
    static func fixtureText(_ name: String) throws -> String {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<12 {
            let packageMarker = dir.appendingPathComponent("Package.swift")
            if FileManager.default.fileExists(atPath: packageMarker.path) {
                let candidate = dir.appendingPathComponent("Tests/Fixtures/sse/\(name).txt")
                guard let data = FileManager.default.contents(atPath: candidate.path),
                      let text = String(data: data, encoding: .utf8)
                else { throw FixtureError.notFound(name) }
                return text
            }
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        throw FixtureError.notFound(name)
    }

    /// Turns fixture text into the same shape `VoiceStream.events` consumes from a live connection: one raw
    /// SSE line per element.
    static func lineStream(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                continuation.yield(String(line))
            }
            continuation.finish()
        }
    }

    static func collect(fixture name: String, format: VoiceCredential.WireFormat) async throws -> [VoiceDelta] {
        let text = try fixtureText(name)
        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: lineStream(text), wireFormat: format) {
            out.append(event)
        }
        return out
    }

    // MARK: - Anthropic Messages (recorded ground truth)

    @Test("Anthropic: text deltas arrive in order and the stream finishes")
    func anthropicTextDeltas() async throws {
        let events = try await Self.collect(fixture: "anthropic-text", format: .anthropicMessages)

        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }
        #expect(!text.isEmpty)
        #expect(events.last == .finished(stopReason: "end_turn"))

        // Order matters: fusing deltas out of order is invisible in a diff and unmistakable spoken aloud.
        let joined = text.joined()
        #expect(joined.contains("OutcomeCoordinator"))
        #expect(joined.hasSuffix("the original request that started it."))
    }

    /// Traced with `VOICECHECK_LLM_TRACE=1 swift run VoiceCheck live --llm …` against a real reply: every
    /// `event:` and `data:` line arrived, and not one blank line did.
    @Test("Anthropic: frames are still delimited when the transport drops SSE's blank lines")
    func anthropicWithoutBlankLines() async throws {
        let text = try Self.fixtureText("anthropic-text")
        let withoutBlanks = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .joined(separator: "\n")

        var events: [VoiceDelta] = []
        for try await event in VoiceStream.events(
            from: Self.lineStream(withoutBlanks), wireFormat: .anthropicMessages
        ) {
            events.append(event)
        }

        let deltas = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }
        #expect(!deltas.isEmpty, "a reply with no blank lines still carries text")
        #expect(events.last == .finished(stopReason: "end_turn"))
        #expect(deltas.joined().contains("OutcomeCoordinator"))
    }

    @Test("Anthropic: a multi-sentence reply still arrives as ordered text deltas that finish")
    func anthropicMultiSentenceDeltas() async throws {
        let events = try await Self.collect(fixture: "anthropic-multi-sentence", format: .anthropicMessages)

        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }
        #expect(text.count > 1, "this fixture's whole point is more than one delta")
        #expect(events.last == .finished(stopReason: "end_turn"))
        #expect(events.filter { if case .toolCall = $0 { return true }; return false }.isEmpty)
    }

    @Test("Anthropic: a tool call is emitted once, complete, and parses")
    func anthropicToolCall() async throws {
        let events = try await Self.collect(fixture: "anthropic-tool", format: .anthropicMessages)

        let calls = events.compactMap { if case let .toolCall(n, j) = $0 { return (n, j) } else { return nil } }
        #expect(calls.count == 1, "the fragmented partial_json must coalesce into exactly one call, not one per fragment")
        #expect(calls[0].0 == "send_to_session")

        // Never string-match a tool input — a dispatched brief is user-visible work going into a live terminal.
        let decoded = try #require(
            try JSONSerialization.jsonObject(with: Data(calls[0].1.utf8)) as? [String: Any]
        )
        let brief = try #require(decoded["brief"] as? String)
        #expect(brief.contains("regression test"))
        #expect(brief.contains("swift test"))

        // Spoken text (block 0) still arrives too — a tool call must not swallow the sentence that preceded it.
        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
        #expect(text.contains("I'll help"))
        #expect(events.last == .finished(stopReason: "tool_use"))

        // The text block's own `content_block_stop` (index 0) is a distinct event from the tool call's — the
        // model finished its sentence before it ever opened the tool_use block, and `.textBlockEnded` is what
        // lets a downstream flush fire there instead of waiting for `message_stop`.
        let textEndIndex = events.firstIndex(of: .textBlockEnded)
        let lastTextIndex = events.lastIndex { if case .text = $0 { return true }; return false }
        let toolCallIndex = events.firstIndex { if case .toolCall = $0 { return true }; return false }
        #expect(textEndIndex != nil, "expected exactly one .textBlockEnded for the text block's own stop")
        #expect(lastTextIndex != nil && textEndIndex! > lastTextIndex!,
                ".textBlockEnded must arrive after the last .text delta")
        #expect(toolCallIndex != nil && textEndIndex! < toolCallIndex!,
                ".textBlockEnded must arrive before the tool call it precedes")
    }

    /// `anthropic-max-tokens.txt` is hand-built (see the fixture's own header for why), but it combines two
    /// things that ARE captured ground truth elsewhere in this file: `message_delta.delta.stop_reason` (real
    /// in `anthropic-text.txt`/`anthropic-tool.txt`) and a `tool_use` content block that stops
    /// mid-`partial_json` with no `content_block_ stop` — the actual shape a `draw` call takes when
    /// `max_tokens` cuts it off before the block completes.
    @Test("Anthropic: a tool call cut off by max_tokens never reaches content_block_stop, and .finished says why")
    func anthropicMaxTokensCutsOffTheToolCall() async throws {
        let events = try await Self.collect(fixture: "anthropic-max-tokens", format: .anthropicMessages)

        // The spoken preamble still arrives — the defect was never that text stopped flowing, it was that the
        // tool call silently vanished.
        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
        #expect(text == "Let me draw that structure for you.")

        // The half-built `draw` call never completes: no content_block_stop for it means `VoiceStream` cannot
        // and must not synthesize one.
        let calls = events.compactMap { if case let .toolCall(n, j) = $0 { return (n, j) } else { return nil } }
        #expect(calls.isEmpty, "a truncated tool_use block must not be reported as a complete call")

        // This is the fix: the turn's end now says WHY it ended, so a caller downstream can tell "the model
        // finished" from "max_tokens cut it off mid tool call" instead of both reading as a bare .finished.
        #expect(events.last == .finished(stopReason: "max_tokens"))
    }

    @Test("Anthropic: a ping keepalive and other unrecognised event types do not falter the parser")
    func anthropicPingAndUnknownEventsAreSkipped() async throws {
        // Not a fixture file: this exercises the resilience branch directly rather than relying on incidental
        // pings inside the real captures (which already exercise it too — see the other tests above).
        let raw = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1"}}

        event: ping
        data: {"type": "ping"}

        event: something_the_provider_added_later
        data: {"type":"something_the_provider_added_later","whatever":true}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_stop
        data: {"type":"message_stop"}
        """
        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: Self.lineStream(raw), wireFormat: .anthropicMessages) {
            out.append(event)
        }
        // The text block's own content_block_stop now yields .textBlockEnded ahead of the eventual .finished
        // — not a new delta type mistaken for one, just the one this fixture's single block actually stops.
        #expect(out == [.text("hi"), .textBlockEnded, .finished(stopReason: nil)])
    }

    /// Malformed-frame tolerance (the `guard ... try? ... else { continue }` in `anthropicEvents`) was
    /// implemented but had no test — a future refactor turning that `try?` into `try` would let one truncated
    /// frame kill a live voice turn, and nothing here would catch it.
    @Test("Anthropic: a truncated data payload is skipped, and the deltas around it still arrive")
    func anthropicTruncatedFrameIsSkippedNotFatal() async throws {
        let original = try Self.fixtureText("anthropic-text")
        var lines = original.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        guard let corruptIndex = lines.firstIndex(where: { $0.contains("OutcomeCoordinator") }) else {
            Issue.record("fixture no longer contains the line this test corrupts — update the anchor")
            return
        }
        // Cut the line off mid-object: unterminated string, unterminated braces.
        let truncated = String(lines[corruptIndex].prefix(60))
        #expect((try? JSONSerialization.jsonObject(with: Data(truncated.utf8))) == nil,
                "the corrupted line must actually be invalid JSON, or this test proves nothing")
        lines[corruptIndex] = truncated

        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: Self.lineStream(lines.joined(separator: "\n")), wireFormat: .anthropicMessages) {
            out.append(event)
        }

        // The corrupted delta contributes no text at all...
        let text = out.compactMap { if case let .text(t) = $0 { return t } else { return nil } }
        #expect(!text.contains { $0.contains("OutcomeCoordinator") })
        // ...but the parser did not stop: the delta before it and the one after it both still arrive, in
        // order, and the stream still ends.
        #expect(text.first == "The")
        #expect(text.last == " original request that started it.")
        #expect(out.last == .finished(stopReason: "end_turn"), "one truncated frame must not take down the rest of the turn")
    }

    /// A 200, a stream, no text, no tool call, no error — and nothing in the log saying what DID arrive.
    @Test("Anthropic: a content block kind the parser has no case for is named, not silently dropped")
    func anthropicUnknownBlockKindIsNamed() async throws {
        let raw = """
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"weighing it up"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_stop
        data: {"type":"message_stop"}
        """
        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: Self.lineStream(raw), wireFormat: .anthropicMessages) {
            out.append(event)
        }
        #expect(out == [.unknown(kind: "thinking"), .unknown(kind: "thinking_delta"),
                        .finished(stopReason: nil)])
    }

    @Test("Anthropic: a provider error event surfaces the provider's own message")
    func anthropicProviderError() async throws {
        // Documented Anthropic error-event shape (`event: error`), matching the branch `VoiceReply.parse`
        // already exercises for the non-streaming body.
        let raw = """
        event: error
        data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
        """
        var out: [VoiceDelta] = []
        for try await event in VoiceStream.events(from: Self.lineStream(raw), wireFormat: .anthropicMessages) {
            out.append(event)
        }
        #expect(out == [.providerError("Overloaded")])
    }

    // MARK: - OpenAI Responses (UNVERIFIED — hand-written, no credential to record from)

    @Test("OpenAI Responses: text deltas arrive in order and the stream finishes — UNVERIFIED, hand-written fixture")
    func openAIResponsesParsesHandWrittenFixture_UNVERIFIED() async throws {
        let events = try await Self.collect(fixture: "openai-responses-text-UNVERIFIED", format: .openAIResponses)

        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }
        #expect(!text.isEmpty)
        #expect(events.last == .finished(stopReason: "completed"))
        #expect(text.joined().contains("FactStore"))

        // The Responses equivalent of Anthropic's content_block_stop for a text block: response.output_text.done.
        #expect(events.contains(.textBlockEnded))
    }

    @Test("OpenAI Responses: a tool call is emitted once, complete, and parses — UNVERIFIED, hand-written fixture")
    func openAIResponsesToolCallParsesHandWrittenFixture_UNVERIFIED() async throws {
        let events = try await Self.collect(fixture: "openai-responses-tool-UNVERIFIED", format: .openAIResponses)

        let calls = events.compactMap { if case let .toolCall(n, j) = $0 { return (n, j) } else { return nil } }
        #expect(calls.count == 1, "the fragmented arguments.delta events must coalesce into exactly one call")
        #expect(calls[0].0 == "send_to_session")

        let decoded = try #require(
            try JSONSerialization.jsonObject(with: Data(calls[0].1.utf8)) as? [String: Any]
        )
        let brief = try #require(decoded["brief"] as? String)
        #expect(brief == "add a regression test for the empty-file case")

        let text = events.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
        #expect(text.contains("I'll dispatch that."))
        #expect(events.last == .finished(stopReason: "completed"))

        // response.output_text.done for the message item arrives before the function_call item's own completion.
        let textEndIndex = events.firstIndex(of: .textBlockEnded)
        let toolCallIndex = events.firstIndex { if case .toolCall = $0 { return true }; return false }
        #expect(textEndIndex != nil)
        #expect(toolCallIndex != nil && textEndIndex! < toolCallIndex!)
    }
}
