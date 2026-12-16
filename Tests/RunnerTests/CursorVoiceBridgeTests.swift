import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

@Suite
struct CursorVoiceBridgeTests {

    private let canvas = Set(VoiceTool.all.map(\.name))

    @Test("speech-only assistant text becomes a content SSE chunk")
    func speechOnly() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let chunks = stream.consume(line: assistant("The build is green."))
        #expect(chunks.count == 1)
        #expect(chunks[0].contains("The build is green."))
        #expect(!chunks[0].contains("tool_calls"))
        let done = stream.finish()
        #expect(done == ["data: [DONE]", ""])
    }

    @Test("CANVAS_TOOL envelope is stripped from speech and emitted as tool_calls")
    func envelopeBecomesToolCall() async throws {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let text = "I'll check.\nCANVAS_TOOL {\"name\":\"recall\",\"arguments\":{\"query\":\"cache\"}}"
        var lines = stream.consume(line: assistant(text))
        lines += stream.finish()
        let events = try await deltas(from: lines)
        #expect(events == [
            .text("I'll check.\n"),
            .toolCallStarted(name: "recall"),
            .textBlockEnded,
            .toolCall(name: "recall", json: "{\"query\":\"cache\"}"),
            .finished(stopReason: "tool_calls")
        ])
    }

    @Test("a marker split across stream-json suffixes still parses")
    func splitMarker() async throws {
        let stream = CursorVoiceBridge.Stream(allowedNames: ["recall"])
        let first = stream.consume(line: assistant("Sure.\nCANVAS_TO"))
        #expect(first.contains(where: { $0.contains("Sure.") }))
        #expect(first.allSatisfy { !$0.contains("tool_calls") && !$0.contains("CANVAS_TO") })
        var lines = stream.consume(line: assistant(
            "Sure.\nCANVAS_TOOL {\"name\":\"recall\",\"arguments\":{\"query\":\"auth\"}}"))
        lines += stream.finish()
        let events = try await deltas(from: first + lines)
        #expect(events.contains(.text("Sure.\n")))
        #expect(events.contains(.toolCall(name: "recall", json: "{\"query\":\"auth\"}")))
        #expect(events.contains(.finished(stopReason: "tool_calls")))
    }

    @Test("unknown tool names are stripped and not dispatched")
    func unknownName() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let text = "Hi.\nCANVAS_TOOL {\"name\":\"read_file\",\"arguments\":{\"path\":\"a.swift\"}}\nDone."
        var lines = stream.consume(line: assistant(text))
        lines += stream.finish()
        #expect(lines.allSatisfy { !$0.contains("tool_calls") })
        #expect(lines.contains(where: { $0.contains("Hi.") && $0.contains("Done.") }))
        #expect(!lines.contains(where: { $0.contains("CANVAS_TOOL") }))
    }

    @Test("a tool not offered on this request is not dispatched")
    func unofferedName() {
        let stream = CursorVoiceBridge.Stream(allowedNames: ["recall"])
        let text = "Hi.\nCANVAS_TOOL {\"name\":\"draw\",\"arguments\":{\"operations\":[]}}\nDone."
        var lines = stream.consume(line: assistant(text))
        lines += stream.finish()
        #expect(lines.allSatisfy { !$0.contains("tool_calls") })
        #expect(lines.contains(where: { $0.contains("Hi.") && $0.contains("Done.") }))
    }

    @Test("cursor-native tool_call lines are ignored")
    func nativeToolCallIgnored() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let native = #"{"type":"tool_call","subtype":"started","tool_call":{"readToolCall":{"args":{"path":"foo.swift"}}}}"#
        #expect(stream.consume(line: native).isEmpty)
        #expect(stream.finish() == ["data: [DONE]", ""])
    }

    @Test("stringified arguments pass through")
    func stringArguments() async throws {
        let stream = CursorVoiceBridge.Stream(allowedNames: ["send_to_session"])
        let text = "CANVAS_TOOL {\"name\":\"send_to_session\",\"arguments\":\"{\\\"brief\\\":\\\"add the route\\\"}\"}"
        var lines = stream.consume(line: assistant(text))
        lines += stream.finish()
        let events = try await deltas(from: lines)
        #expect(events.contains(.toolCall(name: "send_to_session", json: "{\"brief\":\"add the route\"}")))
    }

    @Test("tool prompt lists only the names offered on the request")
    func promptListsAllowedNames() {
        let tools: [[String: Any]] = [
            ["type": "function", "function": ["name": "recall", "description": "x", "parameters": [:]]]
        ]
        let names = CursorVoiceBridge.canvasNames(in: tools)
        #expect(names == ["recall"])
        let listing = String(data: try! JSONSerialization.data(withJSONObject: tools), encoding: .utf8)!
        let prompt = CursorVoiceBridge.toolPrompt(listing: listing, allowedNames: names)
        #expect(prompt.contains("recall"))
        #expect(!prompt.contains("draw"))
        #expect(!prompt.contains("send_to_session"))
        #expect(prompt.contains("CANVAS_TOOL"))
    }

    @Test("a prose mention of CANVAS_TOOL is spoken, not dropped")
    func proseMentionSurvives() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let text = "CANVAS_TOOL is the marker used for tools, then we continue."
        var lines = stream.consume(line: assistant(text))
        lines += stream.finish()
        #expect(lines.allSatisfy { !$0.contains("tool_calls") })
        #expect(lines.contains(where: {
            $0.contains("CANVAS_TOOL") && $0.contains("is the marker used for tools")
        }))
    }

    @Test("partials are spoken as they arrive, and the flush and finished copy are not said again")
    func partialsSpeakOnce() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let delta = assistant("The build", timestamp: true)
        let longer = assistant("The build is green.", timestamp: true)
        let flush = assistant("The build is green.", timestamp: true, modelCallID: "m1")
        let finished = assistant("The build is green.")
        let spoken = (stream.consume(line: delta) + stream.consume(line: longer)
            + stream.consume(line: flush) + stream.consume(line: finished))
            .joined(separator: "\n")
        #expect(spoken.contains("The build"))
        #expect(spoken.contains(" is green."))
        #expect(spoken.components(separatedBy: "The build").count == 2)
        #expect(!spoken.contains("The build is green.The build"))
        let done = stream.finish()
        #expect(done == ["data: [DONE]", ""])
    }

    @Test("a fragment delta is spoken, and a later finished segment that does not extend it is spoken whole")
    func fragmentThenNewSegment() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let first = stream.consume(line: assistant("Hello", timestamp: true)).joined()
        let flush = stream.consume(line: assistant("duplicate", timestamp: true, modelCallID: "m1"))
        let second = stream.consume(line: assistant("The build is green.")).joined()
        #expect(first.contains("Hello"))
        #expect(flush.isEmpty)
        #expect(second.contains("The build is green."))
        #expect(!second.contains("Hello"))
    }

    @Test("an unfinished command at end of stream is spoken")
    func unfinishedCommandSpoken() {
        let stream = CursorVoiceBridge.Stream(allowedNames: canvas)
        let text = "I'll draw it.\nCANVAS_TOOL {\"name\":\"draw\""
        var lines = stream.consume(line: assistant(text))
        lines += stream.finish()
        #expect(lines.allSatisfy { !$0.contains("tool_calls") })
        #expect(lines.contains(where: { $0.contains("I'll draw it.") }))
        #expect(lines.contains(where: { $0.contains("CANVAS_TOOL") }))
    }
}

private func assistant(_ text: String, timestamp: Bool = false, modelCallID: String? = nil) -> String {
    var payload: [String: Any] = [
        "type": "assistant",
        "message": ["content": [["type": "text", "text": text]]]
    ]
    if timestamp { payload["timestamp_ms"] = 1 }
    if let modelCallID { payload["model_call_id"] = modelCallID }
    let data = try! JSONSerialization.data(withJSONObject: payload)
    return String(data: data, encoding: .utf8)!
}

private func deltas(from lines: [String]) async throws -> [VoiceDelta] {
    let stream = AsyncThrowingStream<String, Error> { continuation in
        for line in lines { continuation.yield(line) }
        continuation.finish()
    }
    var events: [VoiceDelta] = []
    for try await event in VoiceStream.events(from: stream, wireFormat: .openAIChatCompletions) {
        events.append(event)
    }
    return events
}
