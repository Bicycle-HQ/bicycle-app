import Foundation
import Testing

@testable import Base
@testable import Runtime
@testable import Work

/// AC14, driven through the REAL entry point a caller actually uses —
/// `DigestExtractor.extract(window:options:)` — rather than through `ProcessRunner.run` directly.
/// `ProcessRunnerTests` already covers the runner's own contract in isolation.
extension ProcessGlobalStateTests {

@Suite(.serialized)
struct RunnerIntegrationTests {

    // MARK: - Fixture helpers

    /// A minimal one-record transcript (a single user turn) and the `TurnWindow` that exactly bounds it —
    /// enough for `DigestExtractor.extract` to read a real trajectory off disk through `TrajectoryReader`,
    /// rather than a stub.
    static func makeWindow(rootText: String, promptID: String = "runner-integration-prompt") throws -> (window: TurnWindow, file: URL) {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-integration-\(UUID().uuidString).jsonl")
        let record: [String: Any] = [
            "type": "user",
            "uuid": "root",
            "message": ["role": "user", "content": rootText],
        ]
        var data = try JSONSerialization.data(withJSONObject: record)
        data.append(0x0A)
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

    /// Writes a well-formed extraction envelope (the `structured_output` shape `DigestExtractor.extract`
    /// parses) to a temp file, so a shell fixture can `cat` it rather than embedding JSON inline in a `-c`
    /// string, which would need its own escaping.
    static func writeEnvelope(verificationStatus: String = "not_verified") throws -> URL {
        let envelope: [String: Any] = [
            "type": "result",
            "subtype": "success",
            "structured_output": [
                "summary": "Fixture summary produced by RunnerIntegrationTests, not a real model run.",
                "changes": ["No files were changed; this is a canned fixture envelope."],
                "verification": "No verification was performed; this is a fixture response.",
                "next_steps": ["None; this is a test fixture."],
                "blockers": ["None."],
                "completion_status": "completed",
                "verification_status": verificationStatus,
                "evidence": ["fixture evidence citation satisfying the schema's minItems requirement"],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-integration-envelope-\(UUID().uuidString).json")
        try data.write(to: url)
        return url
    }

    /// Writes an executable `/bin/sh` script from its body, so a fixture can be handed to
    /// `DigestExtractor.Options.commandOverride` as a plain `(binary, args)` pair with no shell-quoting to
    /// get wrong at the call site.
    static func writeScript(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-integration-\(UUID().uuidString).sh")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Single-quotes a path for embedding in a generated shell script body.
    static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - AC14(a): incomplete output through extract()

    /// A fixture that emits a well-formed envelope and THEN hands its stdout to a `setsid` descendant that
    /// holds the pipe open forever, exiting 0 itself.
    @Test("a well-formed envelope followed by an escaped setsid descendant surfaces incompleteOutput, not a parsed digest",
          .timeLimit(.minutes(1)))
    func escapedDescendantYieldsIncompleteOutputThroughExtract() throws {
        let (window, transcriptFile) = try Self.makeWindow(rootText: "AC14(a) fixture turn — escaped descendant")
        defer { try? FileManager.default.removeItem(at: transcriptFile) }
        let envelopeFile = try Self.writeEnvelope()
        defer { try? FileManager.default.removeItem(at: envelopeFile) }
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-integration-escape-\(UUID().uuidString).pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let escaped = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(escaped, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidFile)
        }
        // perl, because macOS ships no setsid(1).
        let script = try Self.writeScript("""
            cat > /dev/null
            cat \(Self.shellQuote(envelopeFile.path))
            perl -e 'use POSIX; POSIX::setsid(); exec q{sleep 300}' &
            echo $! > \(Self.shellQuote(pidFile.path))
            exit 0
            """)
        defer { try? FileManager.default.removeItem(at: script) }

        let options = DigestExtractor.Options(
            timeout: 2,
            readerGrace: 2,
            commandOverride: (binary: script.path, args: []),
            counter: DigestExtractor.SpawnCounter()
        )

        let result = DigestExtractor.extract(window: window, options: options)
        guard case let .failure(failure) = result else {
            Issue.record("expected .incompleteOutput, got a parsed digest: \(result)")
            return
        }
        guard case .incompleteOutput = failure else {
            Issue.record("expected .incompleteOutput, got \(failure)")
            return
        }
    }

    // MARK: - AC14(b) and AC14(c): no stranded reader, hung child dies at its own bound

    /// Two halves, both issued through `extract` rather than through `ProcessRunner.run` directly: (b) after
    /// an extraction whose child escapes a reader onto a `setsid` descendant, no digest-label reader thread
    /// is left running — the reader gives up at its own deadline rather than blocking on a descendant nothing
    /// can signal.
    @Test("a digest-label reader is never stranded on an escaped descendant, and a hung child that leads its own process group dies at its own bound",
          .timeLimit(.minutes(1)))
    func digestReadersAreNotStrandedAndHungChildrenDieAtTheirBound() throws {
        // (b) — no stranded digest-label reader.
        do {
            let (window, transcriptFile) = try Self.makeWindow(rootText: "AC14(b) fixture turn — no stranded reader")
            defer { try? FileManager.default.removeItem(at: transcriptFile) }
            let envelopeFile = try Self.writeEnvelope()
            defer { try? FileManager.default.removeItem(at: envelopeFile) }
            let pidFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("runner-integration-strand-\(UUID().uuidString).pid")
            defer {
                if let text = try? String(contentsOf: pidFile, encoding: .utf8),
                   let escaped = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    kill(escaped, SIGKILL)
                }
                try? FileManager.default.removeItem(at: pidFile)
            }
            let script = try Self.writeScript("""
                cat > /dev/null
                cat \(Self.shellQuote(envelopeFile.path))
                perl -e 'use POSIX; POSIX::setsid(); exec q{sleep 300}' &
                echo $! > \(Self.shellQuote(pidFile.path))
                exit 0
                """)
            defer { try? FileManager.default.removeItem(at: script) }

            let options = DigestExtractor.Options(
                timeout: 1,
                readerGrace: 1,
                commandOverride: (binary: script.path, args: []),
                counter: DigestExtractor.SpawnCounter()
            )
            let result = DigestExtractor.extract(window: window, options: options)
            guard case .failure = result else {
                Issue.record("expected the extraction to fail against the escaped descendant, got \(result)")
                return
            }

            var stranded = ProcessRunner.activeReaders(label: ProcessRunner.digestLabel)
            for _ in 0..<80 where stranded != 0 {
                usleep(100_000)
                stranded = ProcessRunner.activeReaders(label: ProcessRunner.digestLabel)
            }
            #expect(stranded == 0, "\(stranded) digest-label reader thread(s) left behind after the escaped descendant")
        }

        // (c) — a hung child leading its own process group dies at its own Options.timeout bound, taking its
        // descendant with it.
        do {
            let (window, transcriptFile) = try Self.makeWindow(rootText: "AC14(c) fixture turn — hung child dies at its bound")
            defer { try? FileManager.default.removeItem(at: transcriptFile) }
            let pidFile = FileManager.default.temporaryDirectory
                .appendingPathComponent("runner-integration-hung-\(UUID().uuidString).pid")
            defer { try? FileManager.default.removeItem(at: pidFile) }
            // `&` without job control keeps the grandchild in the shell's own process group, mirroring
            // ProcessRunnerTests's sigkillEscalationReachesDescendants fixture — but driven through extract
            // rather than ProcessRunner.run directly.
            let script = try Self.writeScript("""
                trap '' TERM
                sleep 300 &
                echo $! > \(Self.shellQuote(pidFile.path))
                wait
                """)
            defer { try? FileManager.default.removeItem(at: script) }

            let options = DigestExtractor.Options(
                timeout: 1.5,
                readerGrace: 1,
                commandOverride: (binary: script.path, args: []),
                counter: DigestExtractor.SpawnCounter()
            )
            let start = Date()
            let result = DigestExtractor.extract(window: window, options: options)
            let elapsed = Date().timeIntervalSince(start)

            guard case let .failure(failure) = result else {
                Issue.record("expected .timedOut, got a parsed digest")
                return
            }
            guard case .timedOut = failure else {
                Issue.record("expected .timedOut, got \(failure)")
                return
            }
            #expect(elapsed < 15, "extraction took \(elapsed)s to time out against a 1.5s Options.timeout")

            guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
                  let grandchild = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                Issue.record("the fixture never recorded its grandchild's pid")
                return
            }
            // Reaping is asynchronous once launchd inherits it, so poll rather than asserting on the instant
            // after the signal.
            var alive = true
            for _ in 0..<40 {
                if kill(grandchild, 0) != 0, errno == ESRCH { alive = false; break }
                usleep(50_000)
            }
            if alive {
                kill(grandchild, SIGKILL)   // don't leak it out of the test either
                Issue.record("grandchild \(grandchild) survived the timeout — the process group was not signalled through extract()")
            }
        }
    }
}

}
