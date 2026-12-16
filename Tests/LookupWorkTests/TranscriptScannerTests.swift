import Foundation
import Testing

@testable import Work

/// The brief is typed into a multi-line editor, so newlines, quotes and
/// backslashes are ordinary input — not edge cases. Matching against the raw
/// JSONL line silently failed for all of them, leaving the dispatch pending
/// forever with no error anywhere.
@Suite(.serialized)
struct TranscriptScannerTests {

    /// Builds a transcript line the way Claude Code actually writes one for a
    /// socket-injected turn: properly escaped, and carrying the provenance
    /// markers correlation depends on. An earlier version omitted origin and
    /// promptSource, so the suite exercised a record shape that could never be
    /// attributed to Canvas.
    /// `content` should include the dispatch trailer when standing in for an
    /// injected turn, because that is where the token lives.
    static func userRecord(_ content: String, promptID: String,
                           injected: Bool = true) -> String {
        var object: [String: Any] = [
            "type": "user",
            "promptId": promptID,
            "uuid": UUID().uuidString,
            "message": ["role": "user", "content": content],
        ]
        object["promptSource"] = injected ? "system" : "typed"
        object["origin"] = injected ? ["kind": "peer", "from": "unknown"] : ["kind": "human"]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    /// A record the way a dispatch really lands: the brief, then the trailer
    /// carrying the token. Correlation matches the trailer, so a fixture built
    /// without one is not a dispatch — it is a record that merely resembles one.
    static func dispatched(_ brief: String, token: String, promptID: String,
                           injected: Bool = true) -> String {
        userRecord(brief + Dispatcher.trailer(token: token),
                   promptID: promptID, injected: injected)
    }

    @Test("a plain single-line brief is found")
    func plainBrief() {
        let token = Dispatcher.newToken()
        let jsonl = Self.dispatched("add a rate limiter", token: token, promptID: "p1")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p1")
    }

    @Test("a multi-line brief is found despite escaped newlines")
    func multiLineBrief() {
        let brief = "Add a rate limiter.\n\n100 rpm per key.\nReturn 429."
        let token = Dispatcher.newToken()
        let jsonl = Self.dispatched(brief, token: token, promptID: "p2")
        #expect(!jsonl.contains(brief), "precondition: the raw line is escaped, so it cannot contain the brief")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p2")
    }

    @Test("quotes and backslashes in a brief are handled")
    func quotesAndBackslashes() {
        let brief = #"Use the "strict" flag and escape C:\path\to\file"#
        let token = Dispatcher.newToken()
        let jsonl = Self.dispatched(brief, token: token, promptID: "p3")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p3")
    }

    @Test("unicode and emoji survive the round trip")
    func unicode() {
        let brief = "Fix the café ☕ encoding — naïve façade 日本語"
        let token = Dispatcher.newToken()
        let jsonl = Self.dispatched(brief, token: token, promptID: "p4")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p4")
    }

    @Test("block-style content is searched, not just plain strings")
    func blockContent() {
        let token = Dispatcher.newToken()
        let text = "add a rate limiter" + Dispatcher.trailer(token: token)
        let object: [String: Any] = [
            "type": "user", "promptId": "p5",
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user", "content": [["type": "text", "text": text]]],
        ]
        let jsonl = String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p5")
    }

    @Test("the first matching user record wins, and assistant records are ignored")
    func picksTheRightRecord() {
        let token = Dispatcher.newToken()
        // The assistant echoes the whole trailer back, token and all — which is
        // exactly what an agent summarising its instructions does.
        let echoed = "add a rate limiter" + Dispatcher.trailer(token: token)
        let assistant: [String: Any] = [
            "type": "assistant", "promptId": "WRONG",
            "message": ["role": "assistant", "content": echoed],
        ]
        let jsonl = [
            String(decoding: try! JSONSerialization.data(withJSONObject: assistant), as: UTF8.self),
            Self.dispatched("add a rate limiter", token: token, promptID: "p6"),
        ].joined(separator: "\n")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p6")
    }

    @Test("a brief that is not present returns nil rather than a wrong id")
    func absentBrief() {
        let jsonl = Self.userRecord("something else entirely", promptID: "p7")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: "add a rate limiter") == nil)
    }

    @Test("malformed lines are skipped without aborting the scan")
    func malformedLinesSkipped() {
        let token = Dispatcher.newToken()
        let jsonl = [
            "{not json at all",
            #"{"type":"user","promptId":"no-message","origin":{"kind":"peer"}}"#,
            Self.dispatched("the real one", token: token, promptID: "p8"),
        ].joined(separator: "\n")
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "p8")
    }

    @Test("a human typing the brief in their terminal is not mistaken for our dispatch")
    func typedTurnIsNotOurs() {
        let brief = "add a rate limiter"
        let token = Dispatcher.newToken()
        // Someone pastes the same text into the terminal themselves — trailer
        // and all, because they copied it out of the transcript. It lands FIRST,
        // before our injected turn. Only the origin filter separates them.
        let typed: [String: Any] = [
            "type": "user", "promptId": "THEIRS",
            "promptSource": "typed", "origin": ["kind": "human"],
            "message": ["role": "user", "content": brief + Dispatcher.trailer(token: token)],
        ]
        let injected: [String: Any] = [
            "type": "user", "promptId": "OURS",
            "promptSource": "system", "origin": ["kind": "peer", "from": "unknown"],
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n\(brief)"
                                 + Dispatcher.trailer(token: token)],
        ]
        let jsonl = [typed, injected]
            .map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n")

        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "OURS",
                "a human-typed turn was attributed to Canvas")
    }

    /// Codex round 15 asked for a competing peer record carrying the same token.
    ///
    /// Content alone cannot separate a verbatim relay from the original — if
    /// another peer reproduces the trailer exactly, the two records are
    /// identical where it counts, and no amount of entropy in the token changes
    /// that. What separates them is WHEN: the offset recorded at dispatch. A
    /// record written before the send is not in the window, so it cannot be
    /// mistaken for the turn the send produced.
    ///
    /// So this exercises the real defense on disk, rather than asserting
    /// something vague about ordering in a string.
    @Test("a peer record carrying our token from before the dispatch is out of the window")
    func earlierPeerRecordIsOutsideTheOffsetWindow() throws {
        let token = Dispatcher.newToken()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl")

        // A peer relays Canvas's message onward, trailer and token intact.
        let relay: [String: Any] = [
            "type": "user", "promptId": "RELAY",
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user",
                        "content": "Forwarding what Canvas asked for: ship it"
                                 + Dispatcher.trailer(token: token)],
        ]
        let before = String(decoding: try! JSONSerialization.data(withJSONObject: relay), as: UTF8.self) + "\n"
        FileManager.default.createFile(atPath: file.path, contents: Data(before.utf8))

        // Canvas dispatches now, so this is the offset it records.
        let offset = UInt64(Data(before.utf8).count)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((Self.dispatched("ship it", token: token, promptID: "OURS") + "\n").utf8))
        try handle.close()

        #expect(TranscriptScanner.promptID(inTranscriptAt: file.path, matchingToken: token, after: offset) == "OURS",
                "the relay predates the dispatch and must not be correlated to it")
        // And without the offset the two really are indistinguishable — which is
        // precisely why the offset is not optional.
        #expect(TranscriptScanner.promptID(inTranscriptAt: file.path, matchingToken: token, after: 0) == "RELAY")
    }

    @Test("another peer quoting our brief does NOT complete our dispatch")
    func peerQuotingBriefIsNotOurs() {
        let brief = "ship the thing"
        let ourToken = "abc12345"

        // A different Claude peer sends the same words. It is origin.kind
        // "peer" just like ours, so the origin filter alone cannot separate
        // them — only the token can. This previously matched and marked our
        // dispatch finished when that peer's turn ended.
        let otherPeer: [String: Any] = [
            "type": "user", "promptId": "OTHER-PEER",
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n\(brief)"],
        ]
        let ours: [String: Any] = [
            "type": "user", "promptId": "OURS",
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user",
                        "content": "Another Claude session sent a message:\n\(brief)"
                                 + "\n\n— sent by the user's Canvas app · dispatch \(ourToken)"],
        ]
        let jsonl = [otherPeer, ours]
            .map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n")

        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: ourToken) == "OURS",
                "another peer's turn was attributed to this dispatch")
    }

    @Test("a record with neither origin nor promptSource is not claimed")
    func unknownProvenanceIsNotClaimed() {
        let ambiguous: [String: Any] = [
            "type": "user", "promptId": "UNKNOWN",
            "message": ["role": "user", "content": "add a rate limiter"],
        ]
        let jsonl = String(decoding: try! JSONSerialization.data(withJSONObject: ambiguous), as: UTF8.self)
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: "add a rate limiter") == nil,
                "provenance could not be established, so it must not be claimed")
    }

    // MARK: - A `claude -p` turn (the headless work lane)

    @Test("a -p turn, which carries promptSource sdk and no origin at all, is ours")
    func sdkPromptSourceIsOurs() {
        // OBSERVED on this machine, 2026-08-29: a `claude -p` prompt lands in
        // the transcript with `promptSource: "sdk"`, `userType: "external"`
        // and NO `origin` object whatsoever. The socket path's markers are
        // simply not there, so without this the headless work lane's own
        // turn could never be correlated to its own dispatch.
        let token = Dispatcher.newToken()
        let record: [String: Any] = [
            "type": "user", "promptId": "SDK", "promptSource": "sdk", "userType": "external",
            "message": ["role": "user", "content": "add a rate limiter" + Dispatcher.trailer(token: token)],
        ]
        let jsonl = String(decoding: try! JSONSerialization.data(withJSONObject: record), as: UTF8.self)
        #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == "SDK",
                "a programmatic turn is never typed by a person, so it is ours by definition")
    }

    @Test("a plainly typed turn is still refused, promptSource or not")
    func typedPromptSourceIsStillRefused() {
        let token = Dispatcher.newToken()
        let body = ["role": "user", "content": "add a rate limiter" + Dispatcher.trailer(token: token)]
        let typed: [String: Any] = [
            "type": "user", "promptId": "TYPED", "promptSource": "user", "message": body,
        ]
        let bare: [String: Any] = ["type": "user", "promptId": "BARE", "message": body]
        for record in [typed, bare] {
            let jsonl = String(decoding: try! JSONSerialization.data(withJSONObject: record), as: UTF8.self)
            #expect(TranscriptScanner.promptID(inJSONL: jsonl, matchingToken: token) == nil,
                    "a person can paste a trailer they read; only provenance separates them")
        }
    }

    @Test("the brief cap sits well below the scan window")
    func briefCapIsBelowScanWindow() {
        // The record is the brief plus escaping plus the turn's own output, all
        // inside one window. A cap at or near the limit would be no cap at all.
        #expect(TranscriptScanner.maxBriefBytes * 8 <= TranscriptScanner.scanLimit)
    }

    @Test("the transcript read is bounded, not read-to-end-then-trim", .timeLimit(.minutes(1)))
    func readIsBoundedOnDisk() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("big.jsonl")

        // Our record first, then far more output than the scan window — the
        // shape a long-running turn produces.
        let token = "tok12345"
        let record = Self.dispatched("do the thing", token: token, promptID: "p-big") + "\n"
        FileManager.default.createFile(atPath: file.path, contents: Data(record.utf8))
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        // 3x the scan limit of filler.
        let chunk = Data(String(repeating: "x", count: 1_000_000).utf8)
        for _ in 0..<(3 * TranscriptScanner.scanLimit / 1_000_000) { try handle.write(contentsOf: chunk) }
        try handle.close()

        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! NSNumber
        #expect(size.intValue > TranscriptScanner.scanLimit * 2, "fixture is not larger than the window")

        let started = Date()
        let found = TranscriptScanner.promptID(inTranscriptAt: file.path, matchingToken: token, after: 0)
        let elapsed = Date().timeIntervalSince(started)

        #expect(found == "p-big", "the record at the start of the region must still be found")
        // Reading ~24MB and discarding all but 8MB is measurably slower than
        // reading 8MB. This is a coarse guard, not a benchmark.
        #expect(elapsed < 2.0, "correlation took \(elapsed)s — is it still reading to end?")
    }

    @Test("locateTurn returns the matching record's own byte offset and uuid")
    func locateTurnReturnsOffsetAndUUID() throws {
        let token = Dispatcher.newToken()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("locate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl")

        // A leading line the scan must skip over, so the reported offset is
        // proven to be the MATCHING record's own start — not the window's.
        let noise = #"{"type":"assistant","promptId":"WRONG","message":{"role":"assistant","content":"chatter"}}"#
        let ourUUID = UUID().uuidString
        let ours: [String: Any] = [
            "type": "user", "promptId": "OURS", "uuid": ourUUID,
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user",
                        "content": "ship it" + Dispatcher.trailer(token: token)],
        ]
        let ourLine = String(decoding: try! JSONSerialization.data(withJSONObject: ours), as: UTF8.self)
        let contents = noise + "\n" + ourLine + "\n"
        FileManager.default.createFile(atPath: file.path, contents: Data(contents.utf8))

        let expectedOffset = UInt64(Data((noise + "\n").utf8).count)

        let located = TranscriptScanner.locateTurn(inTranscriptAt: file.path, matchingToken: token, after: 0)
        #expect(located?.promptID == "OURS")
        #expect(located?.uuid == ourUUID)
        #expect(located?.recordOffset == expectedOffset,
                "recordOffset must point at the matching record's own start, not the window's")

        // Reading a JSONL line back from that exact offset must land on the
        // matching record itself, proving the offset is byte-exact and not
        // merely close.
        let handle = try FileHandle(forReadingFrom: file)
        try handle.seek(toOffset: located!.recordOffset)
        let tail = String(decoding: handle.readDataToEndOfFile(), as: UTF8.self)
        try handle.close()
        #expect(tail.hasPrefix(ourLine), "recordOffset did not land exactly on the matching record")
    }

    @Test("locateTurn respects the same offset window as promptID(inTranscriptAt:)")
    func locateTurnRespectsWindow() throws {
        let token = Dispatcher.newToken()
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("locate-window-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("transcript.jsonl")

        // Same shape as earlierPeerRecordIsOutsideTheOffsetWindow above, but
        // exercised through locateTurn instead of promptID.
        let relay: [String: Any] = [
            "type": "user", "promptId": "RELAY", "uuid": UUID().uuidString,
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user",
                        "content": "Forwarding: ship it" + Dispatcher.trailer(token: token)],
        ]
        let before = String(decoding: try! JSONSerialization.data(withJSONObject: relay), as: UTF8.self) + "\n"
        FileManager.default.createFile(atPath: file.path, contents: Data(before.utf8))
        let offset = UInt64(Data(before.utf8).count)

        let ourUUID = UUID().uuidString
        let ours: [String: Any] = [
            "type": "user", "promptId": "OURS", "uuid": ourUUID,
            "origin": ["kind": "peer"], "promptSource": "system",
            "message": ["role": "user",
                        "content": "ship it" + Dispatcher.trailer(token: token)],
        ]
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((String(decoding: try! JSONSerialization.data(withJSONObject: ours), as: UTF8.self) + "\n").utf8))
        try handle.close()

        let located = TranscriptScanner.locateTurn(inTranscriptAt: file.path, matchingToken: token, after: offset)
        #expect(located?.promptID == "OURS")
        #expect(located?.uuid == ourUUID)

        let beforeOffset = TranscriptScanner.locateTurn(inTranscriptAt: file.path, matchingToken: token, after: 0)
        #expect(beforeOffset?.promptID == "RELAY")
    }

    @Test("a token beyond the scan window is not found rather than read into memory")
    func beyondWindowIsNotFound() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("big.jsonl")

        FileManager.default.createFile(atPath: file.path, contents: Data())
        let handle = try FileHandle(forWritingTo: file)
        let chunk = Data(String(repeating: "x", count: 1_000_000).utf8)
        for _ in 0..<(TranscriptScanner.scanLimit / 1_000_000 + 2) { try handle.write(contentsOf: chunk) }
        try handle.write(contentsOf: Data(("\n" + Self.userRecord("late — dispatch zzz99999", promptID: "p-late")).utf8))
        try handle.close()

        // Past the window: correctly not found. The dispatch stays pending and
        // is eventually retired as "outcome unknown" rather than mis-attributed.
        #expect(TranscriptScanner.promptID(inTranscriptAt: file.path, matchingToken: "zzz99999", after: 0) == nil)
    }
}
