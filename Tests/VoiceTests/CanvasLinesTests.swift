import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import Compose
@testable import TestSupport

/// Canvas's own lines are not the voice model's words.
struct CanvasLinesTests {

    /// An Anthropic SSE stream that says `deltas`, in order, and stops.
    static func anthropicText(_ deltas: [String]) -> String {
        var lines = [
            "event: message_start",
            #"data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"usage":{"input_tokens":1,"output_tokens":1}}}"#,
            "",
            "event: content_block_start",
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
            "",
        ]
        for delta in deltas {
            let quoted = String(data: try! JSONSerialization.data(withJSONObject: [delta]), encoding: .utf8)!
                .dropFirst().dropLast()
            lines += [
                "event: content_block_delta",
                #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"# + quoted + "}}",
                "",
            ]
        }
        lines += [
            "event: content_block_stop",
            #"data: {"type":"content_block_stop","index":0}"#,
            "",
            "event: message_delta",
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}"#,
            "",
            "event: message_stop",
            #"data: {"type":"message_stop"}"#,
            "",
        ]
        return lines.joined(separator: "\n")
    }

    /// Answers each request with the next scripted stream.
    final class InlineSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String]
        private var sent: [URLRequest] = []

        init(_ replies: [String]) { self.replies = replies }

        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock()
            sent.append(request.urlRequest)
            let next = replies.isEmpty ? nil : replies.removeFirst()
            lock.unlock()
            guard let next else { return AsyncThrowingStream { $0.finish() } }
            return LLMProcessorTests.lineStream(next)
        }

        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return sent }
    }

    // MARK: Model output

    @Test("a leading label the model copied is stripped, even split across deltas")
    func strippingAcrossDeltas() {
        var stripper = LeadingLabelStripper()
        let out = ["[Can", "vas] The dia", "gram is up."].map { stripper.feed($0) }.joined()
            + stripper.finish()
        #expect(out == "The diagram is up.")
        #expect(LeadingLabelStripper.strip("Canvas: Here it is.") == "Here it is.")
        #expect(LeadingLabelStripper.strip("[Task result] Four callers.") == "Four callers.")
        #expect(LeadingLabelStripper.strip("[Canvas] [Task cancelled] x") == "x")
        // Not labels: left alone.
        #expect(LeadingLabelStripper.strip("Canvases are big.") == "Canvases are big.")
        #expect(LeadingLabelStripper.strip("[1] is the first item.") == "[1] is the first item.")
    }

    @Test("\"[Canvas] x\" from the model is spoken as \"x\"")
    func modelLabelNeverReachesSpeech() async throws {
        let sender = InlineSender([Self.anthropicText(["[Can", "vas] The diagram", " is up."])])
        let rig = await LLMProcessorTests.makeRig(sender: sender)

        await rig.pipeline.push(LLMProcessorTests.requestFrame())
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let spoken = await rig.frames(at: 1).compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.trimmingCharacters(in: .whitespaces) == "The diagram is up.", "got \(spoken)")
    }

    // MARK: History and the request

    @Test("Canvas's lines are context notes in history, and reach the model only inside a user turn")
    func canvasLinesAreContextNotes() async throws {
        let store = ConversationHistoryStore()
        await store.appendUser("draw the flow")
        await store.appendAssistant("Drawing it.")
        await store.appendAgent("[Canvas] The diagram now shows A and B.")
        await store.appendUser("thanks")

        let stored = await store.messages
        #expect(stored.map(\.role) == [.user, .assistant, .context, .user])

        let sent = VoiceRequest.requestMessages(stored)
        #expect(sent.map(\.role) == [.user, .assistant, .user], "got \(sent.map(\.role))")
        #expect(!sent.contains { $0.role == .assistant && $0.text.contains("[Canvas]") })
        let last = try #require(sent.last)
        #expect(last.text.contains("Canvas said to the person: The diagram now shows A and B."),
                "got \(last.text)")
        #expect(last.text.hasSuffix("thanks"))

        // On the wire: no `context` role, and no assistant turn carrying it.
        let request = try VoiceRequest.build(
            credential: LLMProcessorTests.credential(), context: LLMProcessorTests.context(),
            messages: stored)
        let body = try LLMProcessorTests.body(request.urlRequest)
        let roles = (body["messages"] as? [[String: Any]])?.compactMap { $0["role"] as? String } ?? []
        #expect(roles == ["user", "assistant", "user"], "got \(roles)")
    }

    @Test("a fixed line spoken for the turn is stored as a Canvas note, not as the model's reply")
    func fixedLineCommitsAsContext() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        await store.appendUser("look at the failing tests")

        await replies.observe(LLMTextFrame(delta: ReplyProcessor.backgroundWorkNotice))
        await replies.observe(TTSStoppedFrame())

        let messages = await store.messages
        #expect(messages.last?.role == .context, "got \(messages.map(\.role))")
        #expect(!messages.contains { $0.role == .assistant })
    }

    @Test("S5: Canvas never says \"Check out the island\" or that it is drawing")
    func noIslandOrDrawingLine() {
        #expect(!CanvasLines.isFixedLine("Check out the island — it goes deeper."))
        #expect(!CanvasLines.isFixedLine("I'm drawing this on the board."))
    }
}
