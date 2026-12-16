import Foundation
import Testing

@testable import Base
@testable import Work

/// The completion-detection protocol.
@MainActor
@Suite(.serialized)
struct StopEventSpoolTests {

    /// Mirrors a real Stop payload observed from Claude Code, including the fields correlation depends on.
    nonisolated static func payload(_ sessionID: String,
                                    promptID: String = "prompt-1",
                                    extra: String = "") -> String {
        """
        {"session_id":"\(sessionID)","transcript_path":"/tmp/t.jsonl","cwd":"/tmp",\
        "prompt_id":"\(promptID)","permission_mode":"auto","hook_event_name":"Stop",\
        "stop_hook_active":false,"last_assistant_message":"\(extra)"}
        """
    }

    /// Publishes an event exactly the way the installed hook does.
    nonisolated static func publish(_ text: String, in dir: URL) throws {
        let id = UUID().uuidString
        let tmp = dir.appendingPathComponent(".incoming.\(id)")
        try text.write(to: tmp, atomically: true, encoding: .utf8)
        // Published name is NOT dot-prefixed — mirrors the installed hook.
        try FileManager.default.moveItem(at: tmp, to: dir.appendingPathComponent("\(id).event"))
    }

    nonisolated static func temporaryDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("canvas-spool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("a half-written event is never delivered and never lost")
    func partialWriteIsNotConsumed() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var delivered: [String] = []
        let watcher = StopEventWatcher(directory: dir) { delivered.append($0.sessionID) }
        watcher.start()

        // A payload still being written: present on disk, not yet published.
        let inProgress = dir.appendingPathComponent(".incoming.halfway")
        try #"{"session_id":"truncated","cw"#.write(to: inProgress, atomically: true, encoding: .utf8)

        watcher.drain()
        #expect(delivered.isEmpty, "an unpublished fragment must not be delivered")

        // Now it finishes and is published under its real name.
        try FileManager.default.removeItem(at: inProgress)
        try Self.publish(Self.payload("truncated"), in: dir)

        watcher.drain()
        #expect(delivered == ["truncated"], "the event must arrive once it is complete")
    }

    @Test("concurrent writers cannot interleave or lose events")
    func concurrentWritersAllArrive() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var delivered: [String] = []
        let watcher = StopEventWatcher(directory: dir) { delivered.append($0.sessionID) }
        watcher.start()

        // 20 sessions finishing simultaneously, each with a large payload — the case where a shared append
        // would interleave into unparsable JSON.
        let big = String(repeating: "x", count: 20_000)
        DispatchQueue.concurrentPerform(iterations: 20) { i in
            try? Self.publish(Self.payload("session-\(i)", extra: big), in: dir)
        }

        watcher.drain()
        #expect(delivered.count == 20, "expected 20 events, got \(delivered.count)")
        #expect(Set(delivered).count == 20, "events were lost or duplicated")
    }

    @Test("events are consumed exactly once")
    func consumedExactlyOnce() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var delivered: [String] = []
        let watcher = StopEventWatcher(directory: dir) { delivered.append($0.sessionID) }
        watcher.start()

        try Self.publish(Self.payload("once"), in: dir)
        watcher.drain()
        watcher.drain()
        watcher.drain()
        #expect(delivered == ["once"], "redelivered: \(delivered)")
    }

    @Test("events already on disk at launch are swept, not replayed")
    func preExistingEventsAreNotReplayed() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        try Self.publish(Self.payload("stale-from-yesterday"), in: dir)

        var delivered: [String] = []
        let watcher = StopEventWatcher(directory: dir) { delivered.append($0.sessionID) }
        watcher.start()          // baseline captured here
        watcher.drain()
        #expect(delivered.isEmpty, "a turn that finished before launch is not news")

        try Self.publish(Self.payload("fresh"), in: dir)
        watcher.drain()
        #expect(delivered == ["fresh"])
    }

    @Test("unparsable events are dropped rather than retried forever")
    func garbageIsDiscarded() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        var delivered: [String] = []
        let watcher = StopEventWatcher(directory: dir) { delivered.append($0.sessionID) }
        watcher.start()

        try Self.publish("not json at all", in: dir)
        try Self.publish(Self.payload("good"), in: dir)
        watcher.drain()

        #expect(delivered == ["good"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".event") }
        #expect(leftovers.isEmpty, "a bad event was left to be retried forever")
    }

    @Test("end to end: a real hook payload flows through the spool into a completion")
    func realPayloadCompletesADispatch() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let brief = "add a rate limiter"
        let token = Dispatcher.newToken()

        // A transcript record shaped exactly as Claude Code writes one for a socket-injected turn: peer
        // origin, and the dispatch trailer carrying the token.
        let transcript = dir.appendingPathComponent("session.jsonl")
        let record: [String: Any] = [
            "type": "user", "promptId": "prompt-XYZ",
            "promptSource": "system", "origin": ["kind": "peer", "from": "unknown"],
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n"
                                 + brief + Dispatcher.trailer(token: token)],
        ]
        try Data(try JSONSerialization.data(withJSONObject: record))
            .write(to: transcript, options: .atomic)

        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: brief, token: token, transcriptOffset: 0)

        var completed: [PendingDispatch] = []
        let watcher = StopEventWatcher(directory: dir) { event in
            #expect(event.sessionID == "s1")
            #expect(event.promptID == "prompt-XYZ", "prompt_id did not survive parsing")
            // The REAL scanner, not a stand-in — this is the point of the test.
            if let done = tracker.offer(event, promptIDForToken: { _, tok, offset in
                TranscriptScanner.promptID(inTranscriptAt: transcript.path,
                                           matchingToken: tok, after: offset)
            }) { completed.append(done.dispatch) }
        }
        watcher.start()

        try Self.publish(Self.payload("s1", promptID: "prompt-XYZ"), in: dir)
        watcher.drain()

        #expect(completed.count == 1, "the documented payload did not complete the dispatch")
        #expect(completed.first?.brief == brief)
        #expect(!tracker.isAwaiting("s1"))
    }

    @Test("a payload without prompt_id cannot complete, and is visibly not silently accepted")
    func payloadMissingPromptIDDoesNotComplete() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "ours", token: "tok-1", transcriptOffset: 0)

        var sawEvent = false
        let watcher = StopEventWatcher(directory: dir) { event in
            sawEvent = true
            #expect(event.promptID.isEmpty)
            _ = tracker.offer(event, promptIDForToken: { _, _, _ in "turn-A" })
        }
        watcher.start()

        // An older Claude Code that does not send prompt_id.
        try Self.publish(#"{"session_id":"s1","cwd":"/tmp","hook_event_name":"Stop"}"#, in: dir)
        watcher.drain()

        #expect(sawEvent, "the event should still parse and be delivered")
        #expect(tracker.isAwaiting("s1"), "it must not be treated as a completion")
        #expect(tracker.sawEventWithoutPromptID, "the incompatibility must be observable")
    }
}
