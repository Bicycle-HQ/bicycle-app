import Foundation
import Testing

@testable import Base
@testable import Runtime
@testable import Work

/// `ProcessRunner` is the single hardened subprocess runner shared by every caller that shells out,
/// `DigestExtractor` among them.
extension ProcessGlobalStateTests {

@Suite(.serialized)
struct ProcessRunnerTests {

    /// A label unused by production, so this suite's own accounting can never collide with a
    /// concurrently-running `DigestExtractorTests` reader.
    static let testLabel = "process-runner-tests"

    @Test("environment overrides are passed to the child without replacing its base environment")
    func environmentOverridesReachChild() throws {
        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", "printf '%s' \"$CANVAS_VIDEO_NARRATOR\""],
            idleTimeout: 5,
            readerGrace: 2,
            label: Self.testLabel,
            environmentOverrides: ["CANVAS_VIDEO_NARRATOR": "/tmp/canvas-voice-narrator"]
        )

        #expect(output.status == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "/tmp/canvas-voice-narrator")
    }

    // MARK: - Label-partitioned reader accounting

    /// One caller's readers must never move another caller's count — which is only true if the accounting is
    /// genuinely partitioned by label, not a single process-wide counter with a label parameter nobody reads.
    @Test("reader accounting is partitioned by label — one label's activity never appears under another",
          .timeLimit(.minutes(1)))
    func readerCountIsPartitionedByLabel() throws {
        let labelA = "process-runner-tests-partition-a-\(UUID().uuidString)"
        let labelB = "process-runner-tests-partition-b-\(UUID().uuidString)"
        #expect(ProcessRunner.activeReaders(label: labelA) == 0)
        #expect(ProcessRunner.activeReaders(label: labelB) == 0)

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            _ = try? ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", "sleep 1; echo done"],
                idleTimeout: 5,
                readerGrace: 2,
                label: labelA
            )
            done.signal()
        }

        // Wait for labelA's readers to actually start before asserting anything about them.
        var sawReaderOnA = false
        for _ in 0..<50 {
            if ProcessRunner.activeReaders(label: labelA) > 0 {
                sawReaderOnA = true
                break
            }
            usleep(20_000)
        }
        #expect(sawReaderOnA, "labelA readers never started")

        // The actual assertion: while labelA's run holds its readers open, labelB — never passed to any `run`
        // call — must read zero.
        #expect(ProcessRunner.activeReaders(label: labelB) == 0,
                "a labelA run moved labelB's reader count — accounting is not partitioned by label")

        #expect(done.wait(timeout: .now() + 10) == .success, "the labelA run never finished")

        #expect(ProcessRunner.activeReaders(label: labelA) == 0,
                "labelA readers were not cleaned up after the run finished")
    }

    // MARK: - The drained/incompleteOutput rule

    /// A clean exit is not proof the caller has everything.
    @Test("a clean exit with an undrained pipe surfaces incompleteOutput, not truncated output",
          .timeLimit(.minutes(1)))
    func incompleteOutputWhenPipeNeverCloses() throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-runner-drain-\(UUID().uuidString).pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let escaped = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(escaped, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidFile)
        }

        // perl, because macOS ships no setsid(1).
        let escape = "perl -e 'use POSIX; POSIX::setsid(); exec q{sleep 300}'"
        let fixture = "echo hello; \(escape) & echo $! > \(pidFile.path); exit 0"

        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", fixture],
                idleTimeout: 1,
                readerGrace: 1,
                label: Self.testLabel
            )
            Issue.record("returned as complete while the pipe was still open")
        } catch let error as ProcessRunner.RunError {
            guard case .incompleteOutput = error else {
                Issue.record("expected .incompleteOutput, got \(error)")
                return
            }
        }

        // And the reader thread still winds down on its own deadline rather than staying blocked on the
        // escaped descendant forever.
        var stranded = ProcessRunner.activeReaders(label: Self.testLabel)
        for _ in 0..<80 where stranded != 0 {
            usleep(100_000)
            stranded = ProcessRunner.activeReaders(label: Self.testLabel)
        }
        #expect(stranded == 0, "\(stranded) reader thread(s) left behind")
    }

    // MARK: - Getpgid-guarded escalation

    /// `Process.terminate` (SIGTERM) is documented to signal the task and its subtasks — Foundation gives the
    /// launched process its own group.
    @Test("a child that ignores SIGTERM still takes its descendants with it via the process group",
          .timeLimit(.minutes(1)))
    func sigkillEscalationReachesDescendants() throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-runner-tree-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        // `&` without job control keeps the grandchild in the shell's group.
        let fixture = "trap '' TERM; sleep 300 & echo $! > \(pidFile.path); wait"

        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", fixture],
                idleTimeout: 1.5,
                readerGrace: 1,
                label: Self.testLabel
            )
            Issue.record("expected a timeout — the child traps SIGTERM and never exits on its own")
        } catch let error as ProcessRunner.RunError {
            guard case .idle = error else {
                Issue.record("expected .idle, got \(error)")
                return
            }
        }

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
            Issue.record("grandchild \(grandchild) survived the timeout — the process group was not signalled")
        }
    }

    // MARK: - CurrentDirectory

    /// `DigestExtractor` runs its extraction in a fresh empty temp directory rather than wherever Canvas
    /// happens to be running from.
    @Test("currentDirectory sets the child's working directory")
    func currentDirectorySetsChildWorkingDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-runner-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let output = try ProcessRunner.run(
            binary: "/bin/pwd",
            args: [],
            idleTimeout: 5,
            readerGrace: 2,
            label: Self.testLabel,
            currentDirectory: dir
        )

        #expect(output.status == 0)
        let reported = String(decoding: output.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(Self.realPath(reported) == Self.realPath(dir.path),
                "pwd reported `\(reported)`, expected the child's cwd to be `\(dir.path)`")
    }

    /// `realpath(3)`, not `URL.resolvingSymlinksInPath` — the latter proved unreliable for `/tmp` on this
    /// machine (see the test above).
    static func realPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return path }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// `currentDirectory: nil` (the default) must leave the child's working directory alone rather than
    /// forcing it somewhere.
    @Test("a nil currentDirectory leaves the child's working directory untouched")
    func nilCurrentDirectoryIsANoOp() throws {
        let output = try ProcessRunner.run(
            binary: "/bin/pwd",
            args: [],
            idleTimeout: 5,
            readerGrace: 2,
            label: Self.testLabel,
            currentDirectory: nil
        )

        #expect(output.status == 0)
        let reported = String(decoding: output.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = FileManager.default.currentDirectoryPath
        #expect(reported == expected, "pwd reported `\(reported)`, expected the process's own cwd `\(expected)`")
    }

    // MARK: - The stdin writer, against a payload larger than the pipe buffer

    /// A payload written inline, on the calling thread, before the readers start would deadlock the moment it
    /// exceeds the pipe's ~64KB kernel buffer: the child cannot finish reading stdin until it starts running
    /// and draining its own stdout, and this call cannot return from writing stdin until the child has read
    /// enough to unblock the write. 240KB is comfortably past that buffer.
    @Test("a payload larger than the pipe buffer is delivered on stdin without deadlocking",
          .timeLimit(.minutes(1)))
    func stdinPayloadLargerThanPipeBufferIsDelivered() throws {
        var bytes = [UInt8]()
        bytes.reserveCapacity(240_000)
        for i in 0..<240_000 { bytes.append(UInt8(i % 251)) }
        let payload = Data(bytes)

        let output = try ProcessRunner.run(
            binary: "/bin/cat",
            args: [],
            idleTimeout: 10,
            readerGrace: 5,
            label: Self.testLabel,
            input: .data(payload)
        )

        #expect(output.status == 0)
        #expect(output.stdout == payload,
                "stdout (\(output.stdout.count) bytes) did not match the \(payload.count)-byte payload written to stdin")
    }

    /// A small payload — well under the pipe buffer — is the case that would stay green even with a naive
    /// inline write, so it's not a substitute for the large-payload test above.
    @Test("a small stdin payload round-trips and the write end is closed",
          .timeLimit(.minutes(1)))
    func smallStdinPayloadRoundTrips() throws {
        let payload = Data("hello from the stdin writer\n".utf8)

        let output = try ProcessRunner.run(
            binary: "/bin/cat",
            args: [],
            idleTimeout: 5,
            readerGrace: 2,
            label: Self.testLabel,
            input: .data(payload)
        )

        #expect(output.status == 0)
        #expect(output.stdout == payload)
    }

    /// A child that never drains stdin must not yield a "successful" run.
    @Test("a child that never reads stdin fails the run instead of answering a truncated prompt")
    func childThatIgnoresStdinDoesNotSucceed() throws {
        // Well past the pipe buffer, so delivery cannot complete in one write.
        let payload = Data(repeating: UInt8(ascii: "x"), count: 4 * 1024 * 1024)

        var threw: Error?
        var output: ProcessRunner.Output?
        do {
            output = try ProcessRunner.run(
                binary: "/bin/sh",
                // Prints and exits WITHOUT reading a byte of stdin.
                args: ["-c", "echo ignored-your-input"],
                idleTimeout: 5,
                readerGrace: 2,
                label: "stdin-ignored",
                input: .data(payload)
            )
        } catch {
            threw = error
        }

        if let threw {
            guard case ProcessRunner.RunError.incompleteInput = threw else {
                Issue.record("expected incompleteInput, got \(threw)")
                return
            }
        } else {
            Issue.record("run() returned success (status \(output?.status ?? -1)) for a prompt the child never read")
        }

        // And no reader thread may be left behind either way.
        #expect(ProcessRunner.activeReaders(label: "stdin-ignored") == 0, "a reader thread was stranded")
    }

    // MARK: - Cancellation

    /// `CancelToken` is the handle: cancelling it terminates the child, `run` returns promptly with
    /// `.cancelled`, and no reader thread is stranded — the same hygiene every other exit path has.
    @Test("cancelling the token terminates the child and run() throws .cancelled promptly",
          .timeLimit(.minutes(1)))
    func cancelTokenTerminatesTheChild() throws {
        let token = ProcessRunner.CancelToken()
        let label = "cancel-\(UUID().uuidString)"
        let started = Date()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            token.cancel()
        }

        var threw: Error?
        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", "sleep 30; echo never"],
                idleTimeout: 60,
                readerGrace: 2,
                label: label,
                cancellation: token
            )
        } catch {
            threw = error
        }

        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 10, "cancel took \(elapsed)s — it waited for the timeout instead")
        guard let threw, case ProcessRunner.RunError.cancelled = threw else {
            Issue.record("expected .cancelled, got \(String(describing: threw))")
            return
        }
        #expect(ProcessRunner.activeReaders(label: label) == 0, "a reader thread was stranded")
    }

    // MARK: - The idle rule

    /// This is that run in miniature: nearly five seconds of work against an idle window of one and a half.
    @Test("a chatty child outlives an idle window many times shorter than its run",
          .timeLimit(.minutes(1)))
    func chattyChildOutlivesTheIdleWindow() throws {
        let fixture = "i=0; while [ $i -lt 12 ]; do echo tick; sleep 0.4; i=$((i+1)); done; echo done"
        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", fixture],
            idleTimeout: 1.5,
            readerGrace: 1,
            label: Self.testLabel
        )

        #expect(output.status == 0)
        let lines = String(decoding: output.stdout, as: UTF8.self).split(separator: "\n")
        #expect(lines.count == 13, "got \(lines.count) line(s) — the run was cut short mid-stream")
        #expect(lines.last == "done", "the child never reached its last line")
    }

    /// The other half of the same rule: silence still ends a run, and the reason says WHY in those words.
    @Test("a silent child ends at the idle window, and the reason names silence rather than duration",
          .timeLimit(.minutes(1)))
    func silentChildEndsAtTheIdleWindow() throws {
        let started = DispatchTime.now()
        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", "sleep 30"],
                idleTimeout: 1.5,
                readerGrace: 1,
                label: Self.testLabel
            )
            Issue.record("a child silent for its whole idle window returned successfully")
        } catch let error as ProcessRunner.RunError {
            #expect(error.errorDescription?.contains("said nothing") == true,
                    "the reason must name idleness, not total duration: \(error.errorDescription ?? "nil")")
        }
        let elapsed = ProcessRunner.remainingSeconds(until: DispatchTime.now(), from: started)
        #expect(elapsed >= 1.0 && elapsed < 15, "ended after \(elapsed)s — not at its idle window")
    }

    // MARK: - A tool call in flight is not silence

    /// The lines a `claude -p --output-format stream-json` child emits around one tool call, in the shape
    /// `AgentStreamEvent` reads.
    static func toolUseLine(id: String, tool: String) -> String {
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"\#(tool)","input":{"command":"entire graph search"}}]}}"#
    }
    static func toolResultLine(id: String) -> String {
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"done","is_error":false}]}}"#
    }

    /// A tool call in flight is not silence — the clock is held while one is outstanding.
    @Test("a child with a tool call in flight outlives an idle window shorter than the call",
          .timeLimit(.minutes(1)))
    func toolInFlightIsNotSilence() throws {
        let flight = ProcessRunner.ToolFlight()
        let script = "printf '%s\\n' '\(Self.toolUseLine(id: "toolu_1", tool: "Bash"))'; sleep 4; "
            + "printf '%s\\n' '\(Self.toolResultLine(id: "toolu_1"))'; exit 0"
        let started = Date()
        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", script],
            idleTimeout: 1.5,
            readerGrace: 1,
            label: Self.testLabel,
            toolFlight: flight,
            toolCap: 30,
            onStdoutLine: { line in
                for event in AgentStreamEvent.decode(line: line) { flight.accept(event) }
            }
        )
        #expect(output.status == 0)
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed > 3.5, "the run ended after \(elapsed)s — the tool call was cut off")
        #expect(String(decoding: output.stdout, as: UTF8.self).contains("tool_result"),
                "the call's own answer never arrived")
    }

    /// The 120 s rule stays exactly what it was for real silence.
    @Test("a child that goes quiet with no call outstanding is still killed at the idle window",
          .timeLimit(.minutes(1)))
    func silenceWithNoToolOutstandingStillEnds() throws {
        let flight = ProcessRunner.ToolFlight()
        let script = "printf '%s\\n' '\(Self.toolUseLine(id: "toolu_1", tool: "Bash"))'; "
            + "printf '%s\\n' '\(Self.toolResultLine(id: "toolu_1"))'; sleep 30"
        let started = Date()
        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", script],
                idleTimeout: 1.5,
                readerGrace: 1,
                label: Self.testLabel,
                toolFlight: flight,
                toolCap: 30,
                onStdoutLine: { line in
                    for event in AgentStreamEvent.decode(line: line) { flight.accept(event) }
                }
            )
            Issue.record("a child silent with nothing outstanding returned successfully")
        } catch let error as ProcessRunner.RunError {
            #expect(error.errorDescription?.contains("said nothing") == true,
                    "the reason must still name silence: \(error.errorDescription ?? "nil")")
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 15, "ended after \(elapsed)s — the answered call still held the clock")
    }

    /// The other end of the hold: a call that never answers cannot hold a run open forever, and the failure
    /// names the call rather than blaming the agent for silence it was not responsible for.
    @Test("a call that never answers ends the run at the tool cap, naming the tool",
          .timeLimit(.minutes(1)))
    func toolCapNamesTheTool() throws {
        let flight = ProcessRunner.ToolFlight()
        let script = "printf '%s\\n' '\(Self.toolUseLine(id: "toolu_1", tool: "Bash"))'; sleep 30"
        let started = Date()
        var threw: Error?
        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", script],
                idleTimeout: 1.5,
                readerGrace: 1,
                label: Self.testLabel,
                toolFlight: flight,
                toolCap: 3,
                onStdoutLine: { line in
                    for event in AgentStreamEvent.decode(line: line) { flight.accept(event) }
                }
            )
        } catch {
            threw = error
        }
        guard let threw, case let ProcessRunner.RunError.toolStalled(tool, seconds) = threw else {
            Issue.record("expected .toolStalled, got \(String(describing: threw))")
            return
        }
        #expect(tool == "Bash")
        #expect(seconds == 3)
        #expect(threw.localizedDescription.contains("Bash"))
        #expect(threw.localizedDescription.contains("without finishing"))
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed >= 2.5 && elapsed < 20, "ended after \(elapsed)s — not at its tool cap")
    }

    /// Cancellation must not be reachable only through a deadline.
    @Test("a chatty child is still cancelled promptly, mid-stream", .timeLimit(.minutes(1)))
    func chattyChildIsStillCancelledPromptly() throws {
        let token = ProcessRunner.CancelToken()
        let label = "cancel-chatty-\(UUID().uuidString)"
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { token.cancel() }

        let started = Date()
        var threw: Error?
        do {
            _ = try ProcessRunner.run(
                binary: "/bin/sh",
                args: ["-c", "while :; do echo tick; sleep 0.2; done"],
                idleTimeout: 60,
                readerGrace: 2,
                label: label,
                cancellation: token
            )
        } catch {
            threw = error
        }

        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 10, "cancel took \(elapsed)s against a child that never goes quiet")
        guard let threw, case ProcessRunner.RunError.cancelled = threw else {
            Issue.record("expected .cancelled, got \(String(describing: threw))")
            return
        }
        #expect(ProcessRunner.activeReaders(label: label) == 0, "a reader thread was stranded")
    }

    @Test("a token cancelled before the run starts refuses to launch anything")
    func cancelledTokenNeverLaunches() throws {
        let token = ProcessRunner.CancelToken()
        token.cancel()
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() { lock.lock(); n += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        }
        let launches = Counter()
        let observer = ProcessRunner.addLaunchObserver { _ in launches.bump() }
        defer { ProcessRunner.removeLaunchObserver(observer) }

        #expect(throws: ProcessRunner.RunError.self) {
            try ProcessRunner.run(binary: "/bin/sh", args: ["-c", "echo hi"], idleTimeout: 5,
                                  readerGrace: 1, label: "cancel-early", cancellation: token)
        }
        #expect(launches.value == 0)
    }

    // MARK: - Streaming stdout line by line

    /// Records each line and whether `run` had already returned when it arrived.
    private final class LineSink: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        private var _late: [String] = []
        private var _returned = false

        func accept(_ line: String) {
            lock.lock(); defer { lock.unlock() }
            _lines.append(line)
            if _returned { _late.append(line) }
        }
        func markReturned() { lock.lock(); _returned = true; lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
        var late: [String] { lock.lock(); defer { lock.unlock() }; return _late }
    }

    @Test("stdout lines reach the callback in order, while the child is still running",
          .timeLimit(.minutes(1)))
    func streamsStdoutLinesLive() throws {
        let sink = LineSink()
        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", "echo alpha; sleep 0.2; echo beta; sleep 0.2; echo gamma"],
            idleTimeout: 20,
            readerGrace: 2,
            label: Self.testLabel,
            onStdoutLine: { sink.accept($0) }
        )
        sink.markReturned()

        #expect(sink.lines == ["alpha", "beta", "gamma"], "in order, one call per line")
        #expect(sink.late.isEmpty, "every line arrived while the child was still running")
        #expect(String(decoding: output.stdout, as: UTF8.self) == "alpha\nbeta\ngamma\n",
                "the full stdout is still collected and returned exactly as before")
    }

    @Test("a final line with no trailing newline is delivered too", .timeLimit(.minutes(1)))
    func streamsPartialTrailingLine() throws {
        let sink = LineSink()
        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", "printf 'one\\ntwo'"],
            idleTimeout: 20,
            readerGrace: 2,
            label: Self.testLabel,
            onStdoutLine: { sink.accept($0) }
        )
        #expect(sink.lines == ["one", "two"], "EOF closes the last line even without a newline")
        #expect(String(decoding: output.stdout, as: UTF8.self) == "one\ntwo")
    }

    @Test("with no callback the run behaves exactly as it always has", .timeLimit(.minutes(1)))
    func noCallbackIsUnchanged() throws {
        let output = try ProcessRunner.run(
            binary: "/bin/sh", args: ["-c", "echo hello; echo world"],
            idleTimeout: 20, readerGrace: 2, label: Self.testLabel
        )
        #expect(String(decoding: output.stdout, as: UTF8.self) == "hello\nworld\n")
        #expect(output.status == 0)
    }

    // MARK: - Talking back to the child

    /// The whole point of `.interactive`: the child asks something on stdout and BLOCKS until the answer
    /// arrives on stdin. Driven from `onStdoutLine`, on the reader's own thread, which is exactly how
    /// `LookupRunner` answers a `can_use_tool` request.
    @Test("the caller answers the child while it runs, and the exchange completes",
          .timeLimit(.minutes(1)))
    func interactiveExchange() throws {
        let channel = ProcessRunner.StdinChannel()
        let sink = LineSink()
        channel.send("one")

        let script = """
            IFS= read -r first
            printf 'got:%s\\n' "$first"
            IFS= read -r second
            printf 'got:%s\\n' "$second"
            """
        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", script],
            idleTimeout: 20,
            readerGrace: 2,
            label: Self.testLabel,
            input: .interactive(channel),
            onStdoutLine: { line in
                sink.accept(line)
                // Reply to what was read — the child is still blocked on its second `read` at this instant.
                if line == "got:one" { channel.send("two") }
            }
        )
        sink.markReturned()

        #expect(sink.lines == ["got:one", "got:two"], "both halves of the exchange, in order")
        #expect(output.status == 0, "the child exited cleanly after the conversation")
        #expect(String(decoding: output.stdout, as: UTF8.self) == "got:one\ngot:two\n")
    }

    /// A caller cannot close the channel itself: `run` is blocking, so the only thread that knows the
    /// conversation is over is `run`'s own. If the writer waited for a `close` that never comes, every
    /// interactive run would hold a thread until its (half-hour, for work) deadline.
    @Test("an interactive channel nobody closes does not outlive the child",
          .timeLimit(.minutes(1)))
    func interactiveChannelNeverClosedByTheCaller() throws {
        let channel = ProcessRunner.StdinChannel()
        let label = "interactive-unclosed-\(UUID().uuidString)"
        let started = Date()

        let output = try ProcessRunner.run(
            binary: "/bin/sh",
            args: ["-c", "echo done"],   // never reads stdin, exits at once
            idleTimeout: 30,
            readerGrace: 15,
            label: label,
            input: .interactive(channel)
        )

        #expect(output.status == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "done\n")
        #expect(Date().timeIntervalSince(started) < 10,
                "the run waited for a close() that was never coming")
        #expect(ProcessRunner.activeReaders(label: label) == 0, "a reader thread was stranded")
    }

    /// `close` is still the caller's way of saying "no more input", and a child reading to EOF must actually see one.
    @Test("closing the channel gives the child end-of-file", .timeLimit(.minutes(1)))
    func closingTheChannelEndsTheChildsInput() throws {
        let channel = ProcessRunner.StdinChannel()
        channel.send("alpha")
        channel.send("beta")
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { channel.close() }

        let output = try ProcessRunner.run(
            binary: "/bin/cat",
            args: [],
            idleTimeout: 20,
            readerGrace: 2,
            label: Self.testLabel,
            input: .interactive(channel)
        )

        #expect(String(decoding: output.stdout, as: UTF8.self) == "alpha\nbeta\n",
                "`send` appends the newline the protocol needs, and close() is EOF")
        #expect(output.status == 0)
    }

}

}
