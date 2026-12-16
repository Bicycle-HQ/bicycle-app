import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import TestSupport

// The model wrote a tool call as text, made no structured call, and the speech filter read the tag out.
struct ToolMarkupTests {

    // MARK: - The stripper

    @Test("a closing tag split across stream pieces never comes out")
    func splitClosingTag() {
        var stripper = ToolMarkupStripper()
        let out = stripper.feed("Sure, checking now.</func") + stripper.feed("tion>") + stripper.finish()
        #expect(out == "Sure, checking now.")
        #expect(stripper.sawMarkup)
    }

    @Test("an invoke block goes whole, parameter values included")
    func invokeBlock() {
        let pieces = ["Checking. <inv", "oke name=\"look_up\"><parameter name=\"q", "uery\">weather in Pune</param",
                      "eter></invoke> Back soon."]
        var stripper = ToolMarkupStripper()
        let out = pieces.map { stripper.feed($0) }.joined() + stripper.finish()
        #expect(out == "Checking.  Back soon.")
        #expect(stripper.sawMarkup)
    }

    @Test("every listed tag is removed, opening and closing")
    func everyTag() {
        let tags = ["<function=look_up>", "</function>", "<function_calls>", "</function_calls>",
                    "<function_results>", "</function_results>", "<invoke name=\"x\">", "</invoke>",
                    "<parameter name=\"y\">", "</parameter>", "<tool_call>", "</tool_call>",
                    "<ns:invoke name=\"z\">", "</ns:invoke>"]
        for tag in tags {
            let closing = tag.hasPrefix("</")
            // An opening tag suppresses what follows until it closes, so a lone opening tag is placed at the end.
            let text = closing ? "One." + tag + " Two." : "One." + tag
            let result = ToolMarkupStripper.strip(text)
            #expect(result.text == (closing ? "One. Two." : "One."), "\(tag): \(result.text)")
            #expect(result.sawMarkup, "\(tag)")
        }
    }

    @Test("ordinary angle brackets pass through unchanged")
    func ordinaryBrackets() {
        for text in ["a < b and b > c", "use <br> here", "x<y", "the <function> of a", "<b"] {
            let result = ToolMarkupStripper.strip(text)
            if text == "the <function> of a" {
                // `<function>` is itself one of the tags.
                #expect(result.sawMarkup)
            } else {
                #expect(result.text == text, "\(text) became \(result.text)")
                #expect(!result.sawMarkup, "\(text)")
            }
        }
    }

    @Test("a tag cut off by the end of the text is dropped")
    func cutOffTag() {
        let result = ToolMarkupStripper.strip("Done.</func")
        #expect(result.text == "Done.")
        #expect(result.sawMarkup)
    }

    @Test("the speech filter removes tool-call markup")
    func speechFilter() {
        #expect(SpokenText.forSpeech("I've sent that.</function>") == "I've sent that.")
        #expect(!SpokenText.forSpeech("Looking. <invoke name=\"look_up\"></invoke>").contains("invoke"))
    }

    // MARK: - LLMProcessor

    /// One SSE text stream made of the given deltas and no tool call.
    static func textStream(_ deltas: [String]) -> String {
        var lines = [
            "event: message_start",
            #"data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"x","stop_reason":null,"usage":{"input_tokens":1,"output_tokens":1}}}"#,
            "",
            "event: content_block_start",
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
            "",
        ]
        for delta in deltas {
            lines += ["event: content_block_delta", HeldSenderLines.textLine(delta), ""]
        }
        lines += [
            "event: content_block_stop", #"data: {"type":"content_block_stop","index":0}"#, "",
            "event: message_delta",
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":5}}"#, "",
            "event: message_stop", #"data: {"type":"message_stop"}"#, "",
        ]
        return lines.joined(separator: "\n")
    }

    final class TextsSender: VoiceStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String]
        private var sent: [URLRequest] = []
        init(_ texts: [String]) { self.texts = texts }
        func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
            lock.lock()
            sent.append(request.urlRequest)
            let next = texts.isEmpty ? nil : texts.removeFirst()
            lock.unlock()
            guard let next else { return AsyncThrowingStream { $0.finish() } }
            return LLMProcessorTests.lineStream(next)
        }
        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return sent }
    }

    /// A reply that wrote a call as text is spoken without the markup and is not retried.
    @Test("split markup never reaches speech, and a reply with markup is not retried")
    func markupReplyIsNotRetried() async throws {
        let sender = TextsSender([
            Self.textStream(["Sending that now.", "</func", "tion>"]),
            try LLMProcessorTests.fixtureText("anthropic-tool"),
        ])
        let rig = await LLMProcessorTests.makeRig(sender: sender)

        await rig.pipeline.push(LLMProcessorTests.requestFrame())
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()

        let frames = await rig.frames(at: 1)
        let spoken = frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(spoken.contains("Sending that now."))
        #expect(!spoken.contains("<"), "markup reached speech: \(spoken)")
        #expect(!spoken.contains("tion>"), "markup reached speech: \(spoken)")
        #expect(sender.requests.count == 1, "no forced retry")
        #expect(frames.compactMap { $0 as? ToolCallFrame }.isEmpty)
    }

    @Test("a plain reply with no markup and no guard is not retried")
    func plainReplyNotRetried() async throws {
        let sender = TextsSender([Self.textStream(["Pune is warm today."])])
        let rig = await LLMProcessorTests.makeRig(sender: sender)
        await rig.pipeline.push(LLMProcessorTests.requestFrame())
        #expect(await waitUntil(5) { await rig.types(at: 1).contains("LLMResponseEndFrame") })
        await rig.settle()
        #expect(sender.requests.count == 1)
    }

    // MARK: - No evidence character limit

    @Test("evidence carries every passage whole, whatever its length")
    func noEvidenceLimit() {
        let long = String(repeating: "The capture ring holds four seconds of audio. ", count: 100)
        let passages = (1...5).map { BoardEvidenceTests.passage(long + "#\($0)", id: Int64($0)) }
        let context = BoardEvidenceTests.base().addingBoardEvidence(passages)
        for index in 1...5 { #expect(context.prompt.contains(long + "#\(index)")) }

        let candidates = passages.map { BoardPassage(chunk: $0.chunk, score: 1) }
        let options = BoardRetrievalOptions()
        let chosen = BoardRankFusion.select(candidates, maxPassages: options.maxPassages,
                                            maxCharacters: options.maxCharacters)
        #expect(chosen.count == 5)
        #expect(chosen.allSatisfy { !$0.text.hasSuffix("…") })
    }
}
