import Foundation
import Testing

@testable import Base
@testable import Work

/// `TrajectoryReader.read(window:)` reads exactly the fixed byte range a
/// `TurnWindow` names, never the file's current tail, and never more than
/// `windowBytes` off disk. `flatten` then keeps only records reachable from
/// the turn's root by `uuid`/`parentUuid` chain, so a stray record that lands
/// inside the byte range (a later turn's own append, interleaved by
/// coincidence of timing) does not bleed into a digest of a different turn.
@Suite(.serialized)
struct TrajectoryReaderTests {

    // MARK: - Fixture helpers

    /// Builds one JSONL transcript record. `content` is either a `String`
    /// (implicit single text block) or `[[String: Any]]` (typed blocks) —
    /// the same two shapes real Claude Code transcripts use.
    static func record(type: String, uuid: String, parentUUID: String? = nil,
                       isMeta: Bool = false, promptID: String? = nil, content: Any) -> [String: Any] {
        var object: [String: Any] = [
            "type": type,
            "uuid": uuid,
            "message": ["role": type, "content": content],
        ]
        if let parentUUID { object["parentUuid"] = parentUUID }
        if isMeta { object["isMeta"] = true }
        if let promptID { object["promptId"] = promptID }
        return object
    }

    /// Writes each record as one JSONL line and returns the byte offset each
    /// line STARTS at, so a test can build an exact `TurnWindow` without
    /// guessing at encoded lengths.
    @discardableResult
    static func writeJSONL(_ records: [[String: Any]], to url: URL) throws -> [UInt64] {
        var offsets: [UInt64] = []
        var data = Data()
        for record in records {
            offsets.append(UInt64(data.count))
            data.append(try JSONSerialization.data(withJSONObject: record))
            data.append(0x0A)
        }
        try data.write(to: url)
        offsets.append(UInt64(data.count)) // end offset of the last line
        return offsets
    }

    static func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trajectory-reader-tests-\(UUID().uuidString).jsonl")
    }

    // MARK: - AC11: bounded, tail-taken read of an oversized turn

    @Test("a turn far larger than the window is read from its tail, within one MiB")
    func largeTurnIsReadFromTheTail() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "root"
        var records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, content: "HEAD_SENTINEL start of the turn"),
        ]
        // Pad well past windowBytes (1 MiB) with linked assistant records so
        // the turn is unambiguously oversized.
        var parent = rootUUID
        let padding = String(repeating: "x", count: 4_000)
        for i in 0..<400 { // ~400 * ~4KB ≈ 1.6 MB of padding alone
            let uuid = "pad-\(i)"
            records.append(Self.record(type: "assistant", uuid: uuid, parentUUID: parent,
                                  content: [["type": "text", "text": "\(padding)-\(i)"]]))
            parent = uuid
        }
        records.append(Self.record(type: "assistant", uuid: "mid", parentUUID: parent,
                              content: [["type": "text", "text": "MID_SENTINEL"]]))
        records.append(Self.record(type: "assistant", uuid: "tail", parentUUID: "mid",
                              content: [["type": "text", "text": "TAIL_SENTINEL end of the turn"]]))

        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p1")

        let span = window.endOffset - window.startOffset
        #expect(span > TrajectoryReader.windowBytes, "precondition: the fixture must exceed the window bound")

        let text = try TrajectoryReader.read(window: window)

        // Asserts the TOTAL off disk, validation probe included. It used to
        // assert only the final read, so the ~1 MiB probe that preceded it was
        // invisible here and the bound could be violated with this test green.
        #expect(TrajectoryReader.lastReadByteCount
                    <= Int(TrajectoryReader.windowBytes + TrajectoryReader.probeBytes),
               "the reader must never pull more than one window plus one probe off disk, in total")
        #expect(!text.contains("HEAD_SENTINEL"), "the head of an oversized turn must be dropped, not read")
        #expect(text.contains("TAIL_SENTINEL"), "the tail of the turn must survive")
        #expect(text.hasPrefix("[showing only the last 1 MiB of this turn"),
               "an oversized turn must say so, not present a partial turn as complete")
    }

    // MARK: - AC1/AC19: the fixed window, not the file's current tail

    @Test("a turn appended after the window closed is never digested")
    func laterTurnAppendedAfterCorrelationIsNeverDigested() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootA = "turnA-root"
        let recordsA: [[String: Any]] = [
            Self.record(type: "user", uuid: rootA, content: "A_SENTINEL brief for turn A"),
            Self.record(type: "assistant", uuid: "a2", parentUUID: rootA, content: [["type": "text", "text": "A body"]]),
        ]
        let offsetsA = try Self.writeJSONL(recordsA, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsetsA[0],
                                endOffset: offsetsA[recordsA.count], rootUUID: rootA, promptID: "pA")

        // Now append turn B — the AC10 "queued behind a running extraction"
        // and AC19 "retried after relaunch" scenario.
        let rootB = "turnB-root"
        let recordsB: [[String: Any]] = [
            Self.record(type: "user", uuid: rootB, content: "B_SENTINEL brief for turn B"),
            Self.record(type: "assistant", uuid: "b2", parentUUID: rootB, content: [["type": "text", "text": "B body"]]),
        ]
        let existing = try Data(contentsOf: file)
        let appendURL = file
        var combined = existing
        for r in recordsB {
            combined.append(try JSONSerialization.data(withJSONObject: r))
            combined.append(0x0A)
        }
        try combined.write(to: appendURL)

        let text = try TrajectoryReader.read(window: window)
        #expect(text.contains("A_SENTINEL"), "the window's own turn must still be readable")
        #expect(!text.contains("B_SENTINEL"), "a turn appended after the window closed must not appear")
    }

    @Test("a stray record from another turn interleaved inside the byte range is excluded by the uuid chain")
    func interleavedStrayRecordIsExcludedByChain() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "turn-root"
        let records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, content: "REAL_SENTINEL this belongs to the turn"),
            // A record physically inside the byte range but chained to some
            // uuid this turn never produced — e.g. a sibling session's turn
            // whose write raced this one.
            Self.record(type: "assistant", uuid: "stray", parentUUID: "not-in-this-turn",
                  content: [["type": "text", "text": "STRAY_SENTINEL foreign content"]]),
            Self.record(type: "assistant", uuid: "a2", parentUUID: rootUUID,
                  content: [["type": "text", "text": "REAL_TAIL end of the real turn"]]),
        ]
        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p1")

        let text = try TrajectoryReader.read(window: window)
        #expect(text.contains("REAL_SENTINEL"))
        #expect(text.contains("REAL_TAIL"))
        #expect(!text.contains("STRAY_SENTINEL"),
               "a record inside the byte range but unreachable by uuid chain must be excluded")
    }

    // MARK: - AC19: a lost source window is a stated failure, not a substitute turn

    @Test("a transcript truncated below the recorded end offset is sourceWindowLost")
    func truncatedTranscriptIsSourceWindowLost() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "root"
        let records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, content: "brief"),
            Self.record(type: "assistant", uuid: "a2", parentUUID: rootUUID, content: [["type": "text", "text": "body"]]),
        ]
        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p1")

        // Truncate the file to well below the recorded end offset — a
        // compaction or rotation happening after correlation.
        try Data("only a fragment remains".utf8).write(to: file)

        #expect(throws: TrajectoryError.self) {
            try TrajectoryReader.read(window: window)
        }
        do {
            _ = try TrajectoryReader.read(window: window)
            Issue.record("expected sourceWindowLost")
        } catch let error as TrajectoryError {
            guard case .sourceWindowLost(let path, _) = error else {
                Issue.record("expected sourceWindowLost, got \(error)")
                return
            }
            #expect(path == file.path)
        }
    }

    @Test("a transcript rewritten so the root record no longer matches is sourceWindowLost")
    func rewrittenRootRecordIsSourceWindowLost() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "original-root"
        let records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, content: "brief"),
            Self.record(type: "assistant", uuid: "a2", parentUUID: rootUUID, content: [["type": "text", "text": "body"]]),
        ]
        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p1")

        // Rewrite the file keeping the same overall length/shape but giving
        // the record at startOffset a DIFFERENT uuid — the file was rewritten
        // under us (e.g. by a compaction that preserved byte layout).
        let rewritten: [[String: Any]] = [
            Self.record(type: "user", uuid: "different-root", content: "brief"),
            Self.record(type: "assistant", uuid: "a2", parentUUID: "different-root", content: [["type": "text", "text": "body"]]),
        ]
        try Self.writeJSONL(rewritten, to: file)

        do {
            _ = try TrajectoryReader.read(window: window)
            Issue.record("expected sourceWindowLost")
        } catch let error as TrajectoryError {
            guard case .sourceWindowLost = error else {
                Issue.record("expected sourceWindowLost, got \(error)")
                return
            }
        }
    }

    // MARK: - AC6: empty vs. unreadable vs. sourceWindowLost are distinguishable

    @Test("an unreadable (deleted) transcript and a turn with nothing to extract are distinguishable failures")
    func nothingToExtractIsItsOwnReason() throws {
        let missingFile = Self.tempFile() // never written
        let window1 = TurnWindow(transcriptPath: missingFile.path, startOffset: 0, endOffset: 10,
                                 rootUUID: "root", promptID: "p1")

        var unreadableError: TrajectoryError?
        do {
            _ = try TrajectoryReader.read(window: window1)
        } catch let error as TrajectoryError {
            unreadableError = error
        }
        guard case .unreadable(let path, _) = try #require(unreadableError) else {
            Issue.record("expected .unreadable")
            return
        }
        #expect(path == missingFile.path)

        // A turn whose only records are isMeta — the source is fine, the
        // turn just produced nothing worth extracting.
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let rootUUID = "root"
        let records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, isMeta: true, content: "meta only"),
            Self.record(type: "user", uuid: "m2", parentUUID: rootUUID, isMeta: true, content: "also meta"),
        ]
        // The root record itself must be type "user" with a matching uuid to
        // pass window validation even when isMeta — validation only checks
        // type/uuid, not isMeta, and the content is still isMeta so it is
        // excluded from the rendered text.
        let offsets = try Self.writeJSONL(records, to: file)
        let window2 = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                 endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p2")

        var emptyError: TrajectoryError?
        do {
            _ = try TrajectoryReader.read(window: window2)
        } catch let error as TrajectoryError {
            emptyError = error
        }
        guard case .empty(let emptyPath) = try #require(emptyError) else {
            Issue.record("expected .empty")
            return
        }
        #expect(emptyPath == file.path)

        // The two failures must differ, and each must name its own cause.
        #expect(unreadableError != emptyError)
        let unreadableDescription = try #require(unreadableError).errorDescription
        let emptyDescription = try #require(emptyError).errorDescription
        #expect(unreadableDescription != emptyDescription)
    }

    // MARK: - AC12: tool activity survives; system-reminders and meta do not

    @Test("tool_use and tool_result survive flattening in truncated form; system-reminders and isMeta records do not")
    func toolActivitySurvivesFlatteningAndSystemRemindersDoNot() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "root"
        let bigInput = ["path": "/some/very/long/path.swift", "content": String(repeating: "A", count: 1000)]
        let bigResult = String(repeating: "R", count: 2000)

        let records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID,
                  content: "Please fix the bug. <system-reminder>internal instructions that must not appear</system-reminder> Thanks."),
            Self.record(type: "assistant", uuid: "meta1", parentUUID: rootUUID, isMeta: true, content: "housekeeping, should be excluded"),
            Self.record(type: "assistant", uuid: "a1", parentUUID: "meta1", content: [
                ["type": "thinking", "thinking": "internal reasoning, must not appear"],
                ["type": "tool_use", "name": "Edit", "input": bigInput],
            ]),
            Self.record(type: "user", uuid: "u1", parentUUID: "a1", content: [
                ["type": "tool_result", "content": bigResult],
            ]),
            Self.record(type: "assistant", uuid: "a2", parentUUID: "u1", content: [
                ["type": "image", "source": ["type": "base64", "data": "irrelevant"]],
                ["type": "text", "text": "Done."],
            ]),
        ]
        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p1")

        let text = try TrajectoryReader.read(window: window)

        #expect(text.contains("Please fix the bug."))
        #expect(!text.contains("internal instructions that must not appear"),
               "system-reminder spans must be stripped")
        #expect(!text.contains("housekeeping, should be excluded"), "isMeta records must be excluded")
        #expect(!text.contains("internal reasoning, must not appear"), "thinking blocks must be dropped")
        #expect(text.contains("[tool: Edit]"))
        #expect(text.contains("(truncated)"), "an oversized tool_use input must be truncated")
        #expect(text.contains("[result]"))
        #expect(text.contains("[image]"))
        #expect(text.contains("Done."))

        // tool_result content must actually be capped, not merely marked.
        let resultLine = text.split(separator: "\n").first { $0.contains("[result]") }
        #expect(resultLine != nil)
        if let resultLine {
            #expect(resultLine.count < bigResult.count, "tool_result content must be truncated to toolResultCap")
        }
    }

    // MARK: - lastReadByteCount instrumentation on a small, in-bound turn

    @Test("a turn within the window bound is read exactly once, in full, without truncation markers")
    func smallTurnIsReadInFull() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "root"
        let records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, content: "SMALL_SENTINEL a short turn"),
            Self.record(type: "assistant", uuid: "a1", parentUUID: rootUUID, content: [["type": "text", "text": "short reply"]]),
        ]
        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID, promptID: "p1")

        let text = try TrajectoryReader.read(window: window)
        #expect(text.contains("SMALL_SENTINEL"))
        #expect(text.contains("short reply"))
        #expect(!text.hasPrefix("[showing only the last 1 MiB"),
               "a turn within the window bound must not carry the truncation marker")
        #expect(TrajectoryReader.lastReadByteCount == Int(window.endOffset - window.startOffset))
    }

    /// A head-truncated window must never digest the NEXT turn as this one.
    ///
    /// `endOffset` is stamped when the Stop hook fires, not when the turn
    /// ended, so a user who types again in that gap puts the next turn's
    /// opening records inside our byte range. When the tail cut lands inside
    /// this turn's last record, that partial record is dropped and the FOREIGN
    /// root becomes the first whole record in the read — which the
    /// local-anchor rule would then adopt, digesting someone else's turn as
    /// ours and reporting it to the user as what their brief did.
    @Test("a later turn caught inside the byte range is never digested as this turn")
    func laterTurnInsideTheRangeIsNotDigested() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "root-a"
        var records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, promptID: "prompt-A",
                        content: "OURS: the brief that was dispatched"),
        ]
        // One record larger than the whole window, so the tail cut is forced
        // to land INSIDE it and its partial head is discarded.
        let huge = String(repeating: "x", count: Int(TrajectoryReader.windowBytes) + 512 * 1024)
        records.append(Self.record(type: "assistant", uuid: "huge", parentUUID: rootUUID,
                                   content: [["type": "text", "text": huge]]))
        // Turn B: a different prompt entirely, which happens to start before
        // the Stop hook sampled the file size.
        records.append(Self.record(type: "user", uuid: "root-b", promptID: "prompt-B",
                                   content: "FOREIGN_SENTINEL a completely different question"))
        records.append(Self.record(type: "assistant", uuid: "b-reply", parentUUID: "root-b",
                                   content: [["type": "text", "text": "FOREIGN_REPLY_SENTINEL"]]))

        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID,
                                promptID: "prompt-A")
        #expect(window.endOffset - window.startOffset > TrajectoryReader.windowBytes,
               "precondition: the fixture must force a head-truncated read")

        // Either outcome is correct: text that excludes the foreign turn, or a
        // refusal to extract. What must never happen is turn B's content being
        // presented as the result of turn A's brief.
        let text = (try? TrajectoryReader.read(window: window)) ?? ""
        #expect(!text.contains("FOREIGN_SENTINEL"),
               "the next turn's root was digested as this turn")
        #expect(!text.contains("FOREIGN_REPLY_SENTINEL"),
               "the next turn's reply was digested as this turn")
    }


    /// The pathological long-root path must respect the total read bound too.
    ///
    /// A root record longer than `probeBytes` used to make `read()` seek back
    /// to the start and re-read up to a full window for validation, on top of
    /// the tail read — physically pulling 2 MiB + 64 KiB while the cumulative
    /// counter was told only about the delta. Both the bound and the
    /// instrumentation meant to prove it were wrong on this path.
    @Test("a turn whose root record is larger than the probe still respects the total read bound")
    func oversizedRootRecordStaysWithinTheTotalBound() throws {
        let file = Self.tempFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let rootUUID = "root-big"
        // A root record comfortably larger than probeBytes.
        let bigBrief = String(repeating: "b", count: Int(TrajectoryReader.probeBytes) + 128 * 1024)
        var records: [[String: Any]] = [
            Self.record(type: "user", uuid: rootUUID, promptID: "p1", content: bigBrief),
        ]
        // Push the whole turn past the window bound so the tail read happens too.
        var parent = rootUUID
        let chunk = String(repeating: "y", count: 64 * 1024)
        for i in 0..<20 {
            let uuid = "pad-\(i)"
            records.append(Self.record(type: "assistant", uuid: uuid, parentUUID: parent,
                                       content: [["type": "text", "text": "\(chunk)-\(i)"]]))
            parent = uuid
        }
        records.append(Self.record(type: "assistant", uuid: "last", parentUUID: parent,
                                   content: [["type": "text", "text": "LAST_SENTINEL"]]))

        let offsets = try Self.writeJSONL(records, to: file)
        let window = TurnWindow(transcriptPath: file.path, startOffset: offsets[0],
                                endOffset: offsets[records.count], rootUUID: rootUUID,
                                promptID: "p1")
        #expect(window.endOffset - window.startOffset > TrajectoryReader.windowBytes,
               "precondition: the turn must exceed the window bound")

        let text = try TrajectoryReader.read(window: window)

        #expect(TrajectoryReader.lastReadByteCount
                    <= Int(TrajectoryReader.probeCeiling + TrajectoryReader.windowBytes),
               "the long-root path must stay inside probeCeiling + windowBytes, in total")
        #expect(text.contains("LAST_SENTINEL"), "the tail of the turn must still survive")
    }

}
