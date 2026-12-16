import Foundation
import Testing

@testable import Base
@testable import Work

/// D1 — the "why block" extractor.
extension ProcessGlobalStateTests {

@Suite(.serialized)
struct WhyExtractorTests {

    // MARK: - Fixture helpers (modeled on RunnerIntegrationTests)

    /// A two-record transcript — a user root and an assistant reply chained to it — and the `TurnWindow` that
    /// exactly bounds it, so `WhyExtractor.extract` reads a real trajectory off disk through
    /// `TrajectoryReader` rather than a stub.
    static func makeWindow(rootText: String, assistantText: String? = nil,
                           promptID: String = "why-extractor-prompt") throws -> (window: TurnWindow, file: URL) {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("why-extractor-\(UUID().uuidString).jsonl")
        var records: [[String: Any]] = [
            [
                "type": "user",
                "uuid": "root",
                "message": ["role": "user", "content": rootText],
            ],
        ]
        if let assistantText {
            records.append([
                "type": "assistant",
                "uuid": "a1",
                "parentUuid": "root",
                "message": ["role": "assistant", "content": assistantText],
            ])
        }
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record))
            data.append(0x0A)
        }
        try data.write(to: file)
        let window = TurnWindow(
            transcriptPath: file.path,
            startOffset: 0,
            endOffset: UInt64(data.count),
            rootUUID: "root",
            promptID: promptID
        )
        return (window, file)
    }

    /// Writes a well-formed extraction envelope carrying `payload` as its `structured_output`, so a shell
    /// fixture can `cat` it rather than embedding JSON inline in a `-c` string.
    static func writeEnvelope(payload: [String: Any]) throws -> URL {
        let envelope: [String: Any] = [
            "type": "result",
            "subtype": "success",
            "structured_output": payload,
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("why-extractor-envelope-\(UUID().uuidString).json")
        try data.write(to: url)
        return url
    }

    /// Writes an executable `/bin/sh` script from its body, for `WhyExtractor.Options.commandOverride`.
    static func writeScript(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("why-extractor-\(UUID().uuidString).sh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 1. A turn that explicitly weighed an alternative

    @Test("a turn that explicitly weighed and rejected an option yields the decision and that alternative",
          .timeLimit(.minutes(1)))
    func weighedDecisionComesThroughTheSeam() throws {
        let (window, transcriptFile) = try Self.makeWindow(
            rootText: "Pick a store for the outbox queue.",
            assistantText: "I considered SQLite for the outbox, but concurrent writers rule it out — going with Postgres.")
        defer { try? FileManager.default.removeItem(at: transcriptFile) }

        let envelopeFile = try Self.writeEnvelope(payload: [
            "decision": "Going with Postgres for the outbox queue.",
            "alternatives": [
                ["option": "SQLite", "ruled_out_by": "concurrent writers"],
            ],
        ])
        defer { try? FileManager.default.removeItem(at: envelopeFile) }

        let script = try Self.writeScript("""
            cat > /dev/null
            cat \(Self.shellQuote(envelopeFile.path))
            """)
        defer { try? FileManager.default.removeItem(at: script) }

        let counter = DigestExtractor.SpawnCounter()
        let options = WhyExtractor.Options(
            timeout: 30,
            readerGrace: 5,
            commandOverride: (binary: script.path, args: []),
            counter: counter
        )

        let result = WhyExtractor.extract(window: window, options: options)
        guard case let .success(block) = result else {
            Issue.record("expected a parsed WhyBlock, got \(result)")
            return
        }
        #expect(block.decision == "Going with Postgres for the outbox queue.")
        #expect(block.alternatives == [
            WhyBlock.Alternative(option: "SQLite", ruledOutBy: "concurrent writers"),
        ])
        #expect(counter.count == 1, "exactly one spawn for one extraction")
    }

    // MARK: - 2. THE CRITICAL ONE: a mechanical turn

    /// A rename with no reasoning must come back as `decision: nil`, `alternatives: []` — never a
    /// reconstruction — and the prompt the seam captured must carry the never-invent instruction, because
    /// that instruction is the entire point of the ticket.
    @Test("a mechanical turn yields nil decision and empty alternatives, and the prompt carries the never-invent instruction",
          .timeLimit(.minutes(1)))
    func mechanicalTurnYieldsRepresentedAbsence() throws {
        let (window, transcriptFile) = try Self.makeWindow(
            rootText: "Rename WidgetStore.swift to CardStore.swift.",
            assistantText: "Renamed WidgetStore.swift to CardStore.swift and updated the two import sites.")
        defer { try? FileManager.default.removeItem(at: transcriptFile) }

        let envelopeFile = try Self.writeEnvelope(payload: [
            "decision": NSNull(),
            "alternatives": [] as [Any],
        ])
        defer { try? FileManager.default.removeItem(at: envelopeFile) }

        let promptFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("why-extractor-prompt-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: promptFile) }

        // Captures the prompt off stdin BEFORE responding — the same drain-then-respond discipline every
        // fixture in this serialized group follows — which is what lets this test assert on the exact prompt
        // text the model would have been sent.
        let script = try Self.writeScript("""
            cat > \(Self.shellQuote(promptFile.path))
            cat \(Self.shellQuote(envelopeFile.path))
            """)
        defer { try? FileManager.default.removeItem(at: script) }

        let counter = DigestExtractor.SpawnCounter()
        let options = WhyExtractor.Options(
            timeout: 30,
            readerGrace: 5,
            commandOverride: (binary: script.path, args: []),
            counter: counter
        )

        let result = WhyExtractor.extract(window: window, options: options)
        #expect(result == .success(WhyBlock(decision: nil, alternatives: [])),
                "a mechanical turn must come back as represented absence, got \(result)")

        let prompt = try String(contentsOf: promptFile, encoding: .utf8)
        #expect(prompt.contains("Report ONLY alternatives"),
                "the prompt must restrict alternatives to what the transcript explicitly shows")
        #expect(prompt.contains("Never reconstruct"),
                "the prompt must carry the never-invent instruction — the honesty requirement is the point of the ticket")
        #expect(prompt.contains("CardStore.swift"),
                "the prompt must contain the actual transcript text")
    }

    // MARK: - 3. Empty window: no model call at all

    @Test("an empty window returns represented absence without spawning anything",
          .timeLimit(.minutes(1)))
    func emptyWindowSkipsTheSeamEntirely() throws {
        // A real transcript file, but a window bounding zero bytes of it — the shape a Stop event stamped
        // before the root record flushed produces.
        let (bounded, transcriptFile) = try Self.makeWindow(rootText: "unused")
        defer { try? FileManager.default.removeItem(at: transcriptFile) }
        let window = TurnWindow(
            transcriptPath: bounded.transcriptPath,
            startOffset: 0,
            endOffset: 0,
            rootUUID: "root",
            promptID: "why-extractor-empty"
        )

        // A fixture that PROVES it never ran by leaving a marker behind if it does.
        let markerFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("why-extractor-marker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: markerFile) }
        let script = try Self.writeScript("""
            touch \(Self.shellQuote(markerFile.path))
            cat > /dev/null
            """)
        defer { try? FileManager.default.removeItem(at: script) }

        let counter = DigestExtractor.SpawnCounter()
        let options = WhyExtractor.Options(
            timeout: 30,
            readerGrace: 5,
            commandOverride: (binary: script.path, args: []),
            counter: counter
        )

        let result = WhyExtractor.extract(window: window, options: options)
        #expect(result == .success(WhyBlock(decision: nil, alternatives: [])),
                "a turn with nothing in it has no reasoning to lose — absence, not a failure, and got \(result)")
        #expect(counter.count == 0, "the spawn counter must never move for an empty window")
        #expect(!FileManager.default.fileExists(atPath: markerFile.path),
                "the fixture ran — the model was called for an empty window")
    }

    // MARK: - 4. JSON round-trip

    @Test("WhyBlock round-trips through JSON, absence included")
    func whyBlockRoundTripsThroughJSON() throws {
        let full = WhyBlock(
            decision: "Going with Postgres for the outbox queue.",
            alternatives: [
                WhyBlock.Alternative(option: "SQLite", ruledOutBy: "concurrent writers"),
                WhyBlock.Alternative(option: "an in-memory queue", ruledOutBy: "must survive relaunch"),
            ])
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let fullData = try encoder.encode(full)
        #expect(try decoder.decode(WhyBlock.self, from: fullData) == full)
        let fullJSON = String(decoding: fullData, as: UTF8.self)
        #expect(fullJSON.contains("ruled_out_by"),
                "the wire key matches what the model-side schema asks for, so the same shape decodes from either origin")

        let empty = WhyBlock(decision: nil, alternatives: [])
        let emptyData = try encoder.encode(empty)
        #expect(try decoder.decode(WhyBlock.self, from: emptyData) == empty)

        // Absence must be representable from the sparsest inputs too — a bare `{}` and an explicit null are
        // both the empty block.
        #expect(try decoder.decode(WhyBlock.self, from: Data("{}".utf8)) == empty)
        #expect(try decoder.decode(WhyBlock.self, from: Data(#"{"decision":null,"alternatives":[]}"#.utf8)) == empty)
    }

    // MARK: - 5. Defaults: identical to DigestExtractor

    @Test("the defaults match DigestExtractor, and the prompt is cut at the same character cap",
          .timeLimit(.minutes(1)))
    func budgetMatchesDigestExtractor() throws {
        #expect(WhyExtractor.Options.default.model == DigestExtractor.Options.default.model)
        #expect(WhyExtractor.Options.default.timeout == DigestExtractor.Options.default.timeout)
        #expect(WhyExtractor.Options.default.readerGrace == DigestExtractor.Options.default.readerGrace)

        // A turn far larger than TrajectoryReader.characterCap: the same reader serves both extractors, so
        // the prompt actually delivered must arrive cut to the same cap DigestExtractor pays for.
        let huge = "weighed nothing, wrote much — " + String(repeating: "x", count: 200_000)
        let (window, transcriptFile) = try Self.makeWindow(rootText: huge)
        defer { try? FileManager.default.removeItem(at: transcriptFile) }

        let envelopeFile = try Self.writeEnvelope(payload: [
            "decision": NSNull(),
            "alternatives": [] as [Any],
        ])
        defer { try? FileManager.default.removeItem(at: envelopeFile) }

        let promptFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("why-extractor-bigprompt-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: promptFile) }
        let script = try Self.writeScript("""
            cat > \(Self.shellQuote(promptFile.path))
            cat \(Self.shellQuote(envelopeFile.path))
            """)
        defer { try? FileManager.default.removeItem(at: script) }

        let options = WhyExtractor.Options(
            timeout: 30,
            readerGrace: 5,
            commandOverride: (binary: script.path, args: []),
            counter: DigestExtractor.SpawnCounter()
        )
        let result = WhyExtractor.extract(window: window, options: options)
        guard case .success = result else {
            Issue.record("expected the capped extraction to succeed, got \(result)")
            return
        }

        let prompt = try String(contentsOf: promptFile, encoding: .utf8)
        #expect(prompt.contains("[earlier turn output omitted]"),
                "the cut must be marked in the text, exactly as it is for a digest")
        #expect(prompt.count < TrajectoryReader.characterCap + 4_000,
                "prompt was \(prompt.count) characters — the transcript portion must be capped at TrajectoryReader.characterCap (\(TrajectoryReader.characterCap)), leaving only instruction overhead past it")
    }
}

}
