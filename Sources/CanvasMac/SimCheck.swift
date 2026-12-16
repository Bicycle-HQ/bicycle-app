import Base
import Runtime
import Perceive
import Decide
import Work
import Foundation

// `swift run CanvasMac sim --script <file.json> [--out <ledger.json>]`
// A voice session that starts after speech-to-text: only the mic, ASR, speaker and dispatcher are substituted.
enum SimCheck {

    // MARK: - Entry

    static func run(arguments: [String]) async -> Int32 {
        let config: SimConfig
        do {
            config = try SimConfig.parse(arguments)
        } catch let error as SimConfigError {
            if case .helpRequested = error {
                print(SimConfig.usage)
                return 0
            }
            print("FAIL — \(error.message)")
            print("\n\(SimConfig.usage)")
            return 1
        } catch {
            print("FAIL — \(error)")
            return 1
        }

        // Set before anything reads it: `ModelTrace.enabled` is resolved once on first access.
        if config.trace { setenv("CANVAS_MODEL_TRACE", "1", 1) }

        var scripts: [SimScript] = []
        do {
            for named in try config.scriptURLs() {
                do {
                    scripts.append(try SimScript.load(named.url))
                } catch {
                    // A file found by expanding a directory is skipped out loud; a file named outright must be a script.
                    guard named.fromDirectory else { throw error }
                    print("skipped \(named.url.lastPathComponent) — \(error.localizedDescription)")
                }
            }
        } catch {
            print("FAIL — \(error.localizedDescription)")
            return 1
        }
        guard !scripts.isEmpty else {
            print("FAIL — no scripts found")
            return 1
        }

        // Checked before a pipeline is built: a run that cannot answer is not worth the model load.
        guard VoiceCredential.resolve(repoPath: config.repoPath) != nil
            || AppSettings.current.modelChoice == .customEndpoint else {
            print("""
            FAIL — no LLM credential, so the voice model cannot answer a turn.

            Add CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY to \
            \(config.repoPath)/.env (or export it) and run again.
            """)
            return 1
        }

        print("Canvas sim check — the REAL voice chain, driven by written transcripts")
        print("  repo       \(config.repoPath)")
        print("  scripts    \(scripts.map(\.name).joined(separator: ", "))")
        print("  model      \(AppSettings.current.voiceModelID) via \(AppSettings.current.modelChoice.rawValue)")
        print("  routing    \(AppSettings.current.backgroundModelRoutingMode.rawValue)")
        print("  policy     \(AppSettings.current.dispatchPolicy.rawValue)")
        print("  trace      \(config.trace ? "on" : "off")")
        print("")

        let telemetry = ProcessInfo.processInfo.environment["CANVAS_SIM_TELEMETRY"] == "1"
        if telemetry {
            Telemetry.shared.start()
            await ProductAnalytics.shared.startHeadless()
        }

        var failures = 0
        var ledgers: [[String: Any]] = []
        for script in scripts {
            let result = await runOne(script: script, config: config)
            ledgers.append(result.ledger)
            failures += result.failures
            print("")
        }
        if telemetry {
            await ProductAnalytics.shared.shutdown(timeout: .seconds(3))
            await Telemetry.shared.shutdown(timeout: .seconds(5))
        }

        if let out = config.outputURL {
            do {
                let data = try JSONSerialization.data(
                    withJSONObject: ledgers, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                try data.write(to: out)
                print("ledger → \(out.path)")
            } catch {
                print("could not write the ledger — \(error.localizedDescription)")
                failures += 1
            }
        }
        if config.trace, let path = newestTraceFile() {
            print("model trace → \(path)")
        }
        return failures == 0 ? 0 : 1
    }

    // MARK: - One script

    private struct ScriptResult {
        let ledger: [String: Any]
        let failures: Int
    }

    private static func runOne(script: SimScript, config: SimConfig) async -> ScriptResult {
        print("──────────────────────────────────────────────────────────────")
        print("▶ \(script.name)  ·  \(script.turns.count) turn(s)")
        print("──────────────────────────────────────────────────────────────")

        let repoPath = script.repo ?? config.repoPath
        let recorder = SimRecorder()
        let transcriber = SimTranscriber()
        let dispatcher = SimDispatcher(recorder: recorder, repoPath: repoPath)
        for seed in script.running { dispatcher.seed(seed) }
        if !script.running.isEmpty {
            print("  pre-seeded running: "
                  + script.running.map { "\($0.harness ?? HarnessRegistry.current.defaultID.rawValue): \($0.brief)" }.joined(separator: " | "))
        }

        let pipeline: Pipeline
        do {
            pipeline = try await VoicePipelineFactory.build(
                sessionID: script.session ?? "sim-check",
                repoPath: repoPath,
                microphone: SilentCapture(),
                sender: URLSessionSender(),
                speechPlayer: SimSilentPlayer(),
                dispatcher: dispatcher,
                vad: SimNeverSpeechVAD(),
                transcriber: transcriber,
                onFatalError: { message in
                    Task { await recorder.record("note", "FATAL from MicrophoneSource: \(message)") }
                },
                inFlight: { [dispatcher] in dispatcher.inFlight() },
                tap: { stage in SimTap.position(for: stage).map { SimTap(position: $0, recorder: recorder) } }
            ).pipeline
        } catch {
            print("  FAILED TO BUILD — \(error.localizedDescription)")
            return ScriptResult(
                ledger: ["script": script.name, "error": error.localizedDescription, "events": []],
                failures: 1)
        }

        await pipeline.start()

        for (index, turn) in script.turns.enumerated() {
            await recorder.beginTurn(index)
            await recorder.record("said", turn.say)
            print("  ── turn \(index + 1) ──")
            print("  said      \"\(turn.say)\"")

            await transcriber.arm(turn.say)
            await pipeline.push(UserStartedSpeakingFrame())
            await pipeline.push(UserStoppedSpeakingFrame(
                reason: .silence, decisionReason: "sim", silenceSeconds: 0))

            let settle = Double(turn.settleMs ?? config.settleMilliseconds) / 1000
            let timeout = Double(turn.timeoutMs ?? config.timeoutMilliseconds) / 1000
            let quiet = await waitForTurnDone(recorder: recorder, settle: settle, timeout: timeout)
            if !quiet {
                await recorder.record("note", String(
                    format: "turn %d was still producing frames at its %.0f s timeout", index + 1, timeout))
            }
            // The silent speaker never closes a question's session, so without this report the next scripted turn is heard as a barge-in.
            if await recorder.isSpeaking {
                await pipeline.push(TTSStoppedFrame())
                await recorder.speakerFinished()
            }
            printTimeline(await recorder.events(inTurn: index))
        }

        await pipeline.stop()

        let events = await recorder.all()
        let verdicts = SimExpectation.evaluate(script.expect, over: events)
        print("")
        for verdict in verdicts {
            print("  \(verdict.passed ? "PASS" : "FAIL")  \(verdict.description) — \(verdict.detail)")
        }
        if verdicts.isEmpty { print("  (no expectations in this script)") }

        let failures = verdicts.filter { !$0.passed }.count
        let ledger: [String: Any] = [
            "script": script.name,
            "repo": repoPath,
            "events": events.map(\.json),
            "expectations": verdicts.map { ["expectation": $0.description, "passed": $0.passed, "detail": $0.detail] },
            "passed": failures == 0,
        ]
        return ScriptResult(ledger: ledger, failures: failures)
    }

    /// At rest AND quiet for `settle`: quiet alone lets the next turn land on an armed interruption gate (instant playback).
    /// Polled, not signalled: resuming a continuation from inside a frame delivery risks a hang.
    private static func waitForTurnDone(recorder: SimRecorder,
                                        settle: TimeInterval,
                                        timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if await recorder.quietSeconds() >= settle, await recorder.isAtRest { return true }
        }
        return false
    }

    // MARK: - Reporting

    private static func printTimeline(_ events: [SimRecorder.Event]) {
        for event in events where event.kind != "said" {
            let detail = event.text.isEmpty ? "" : " \"\(SimRecorder.oneLine(event.text))\""
            let extra = event.fields.isEmpty
                ? ""
                : "  [" + event.fields.sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }.joined(separator: " ") + "]"
            print(String(format: "  %6dms %@%@%@",
                         event.ms, pad(event.kind, 13), detail, extra))
        }
    }

    /// Manual padding: `%-13@` ignores the width flag on this platform.
    private static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    private static func newestTraceFile() -> String? {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["CANVAS_MODEL_TRACE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".canvas-mac/model-traces", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "jsonl" }
            .max { left, right in
                let leftDate = (try? left.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let rightDate = (try? right.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return leftDate < rightDate
            }?.path
    }
}

// MARK: - The ledger

actor SimRecorder {
    struct Event: Sendable {
        let ms: Int
        let turn: Int
        let kind: String
        let text: String
        let fields: [String: String]

        var json: [String: Any] {
            var out: [String: Any] = ["ms": ms, "turn": turn, "kind": kind]
            if !text.isEmpty { out["text"] = text }
            for (key, value) in fields { out[key] = value }
            return out
        }
    }

    private var events: [Event] = []
    private var turn = 0
    private let started = Date()
    private var lastEventAt = Date()

    func beginTurn(_ index: Int) {
        turn = index
        lastEventAt = Date()
    }

    func record(_ kind: String, _ text: String = "", fields: [String: String] = [:]) {
        events.append(Event(
            ms: Int(Date().timeIntervalSince(started) * 1000),
            turn: turn, kind: kind, text: text, fields: fields))
        lastEventAt = Date()
    }

    func quietSeconds() -> TimeInterval { Date().timeIntervalSince(lastEventAt) }

    // MARK: - Is the turn actually over?

    /// The turn loop must not push the next turn's words while this is true.
    private(set) var isSpeaking = false
    private var state = "listening"

    var isAtRest: Bool {
        if isSpeaking { return false }
        return state == "listening" || state == "off" || state == "confirming"
    }

    func speakerStarted() { isSpeaking = true }
    func speakerFinished() { isSpeaking = false }
    func noteState(_ name: String) { state = name }
    func all() -> [Event] { events }
    func events(inTurn index: Int) -> [Event] { events.filter { $0.turn == index } }

    nonisolated static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - The taps

/// Always `.pass`: a tap that consumed anything would change what it measures. Each position records only frames it sees first.
actor SimTap: FrameProcessor {
    enum Position: Sendable {
        case asr           // behind ASRProcessor: the committed transcript
        case llm           // behind LLMProcessor: reply deltas and tool calls
        case confirmation  // behind ConfirmationGate: questions, dispatches, cancels
        case speech        // behind the chunker: the text handed to the speaker
        case tail          // behind OutcomeGate: outcomes and states
    }

    private let position: Position
    private let recorder: SimRecorder
    private var reply = ""

    init(position: Position, recorder: SimRecorder) {
        self.position = position
        self.recorder = recorder
    }

    static func position(for stage: String) -> Position? {
        switch stage {
        case "asr": return .asr
        case "cue": return .llm
        case "confirmation": return .confirmation
        case "chunker": return .speech
        case "outcomeGate": return .tail
        default: return nil
        }
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch position {
        case .asr:
            if let transcription = frame as? TranscriptionFrame {
                await recorder.record("transcript", transcription.text)
            }
        case .llm:
            switch frame {
            case let delta as LLMTextFrame:
                reply += delta.delta
            case let call as ToolCallFrame:
                await recorder.record("tool", call.name, fields: call.input.mapValues {
                    String(SimRecorder.oneLine($0).prefix(200))
                })
            case let end as LLMResponseEndFrame:
                let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                reply = ""
                await recorder.record("reply", text, fields: ["stop": end.stopReason ?? "-"])
            default: break
            }
        case .confirmation:
            switch frame {
            case let request as ConfirmationRequestFrame:
                await recorder.record("confirmation", request.understood.isEmpty ? request.brief : request.understood,
                                      fields: ["brief": String(SimRecorder.oneLine(request.brief).prefix(200))])
            case let dispatch as DispatchFrame:
                await recorder.record("dispatchFrame", dispatch.brief, fields: [
                    "askedFirst": "\(dispatch.askedFirst)",
                    "intent": dispatch.intent?.rawValue ?? "-",
                    "kind": dispatch.kind.lookupVerb?.rawValue ?? "work",
                ])
            default: break
            }
        case .speech:
            if let tts = frame as? TTSTextFrame {
                await recorder.record("spoken", tts.chunk.text)
            }
            if frame is TTSStartedFrame { await recorder.speakerStarted() }
            if frame is TTSStoppedFrame { await recorder.speakerFinished() }
        case .tail:
            switch frame {
            case let outcome as OutcomeFrame:
                var fields = ["detail": String(SimRecorder.oneLine("\(outcome.outcome)").prefix(200))]
                // A separate field, not a name suffix: `outcome` expectations match the name by equality.
                if let reason = outcome.outcome.abandonedReason {
                    fields["reason"] = Self.name(of: reason)
                }
                await recorder.record("outcome", Self.name(of: outcome.outcome), fields: fields)
            case let state as StateFrame:
                await recorder.record("state", "\(state.state)")
                await recorder.noteState(Self.name(describing: state.state))
            case let error as ErrorFrame:
                await recorder.record("error", error.message, fields: ["fatal": "\(error.fatal)"])
            default: break
            }
        }
        return .pass
    }

    static func name(of outcome: TurnOutcome) -> String {
        name(describing: outcome)
    }

    static func name(of reason: TurnAbandonedReason) -> String {
        name(describing: reason)
    }

    static func name(describing value: Any) -> String {
        let described = String(describing: value)
        return described.prefix(while: { $0 != "(" }).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Substituted seams

actor SimTranscriber: StreamingTranscribing {
    private var pending = ""

    func arm(_ text: String) { pending = text }
    func append(_ audio: CapturedAudio) async throws {}
    func volatileTranscript() async -> String { pending }
    func confirmTranscript() async throws -> String {
        let text = pending
        pending = ""
        return text
    }
    func reset() async { pending = "" }
}

/// Skips loading the real Silero model (twenty seconds of CoreML compilation) for a classifier never asked anything.
struct SimNeverSpeechVAD: VoiceActivityClassifying {
    func classify(_ audio: CapturedAudio) async throws -> Bool { false }
}

struct SimSilentPlayer: UtterancePlaying {
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async { onStart() }
    func play(_ chunk: SpeechChunk, kind: PlaybackKind,
              onStart: @escaping @Sendable () -> Void) async { onStart() }
    func cancelCurrent() async {}
}

/// Resolves the route as the app does, so the ledger names the app's route.
/// A lock-backed class, not an actor: `inFlight` is read synchronously from `LLMProcessor`'s context closure.
final class SimDispatcher: VoiceDispatching, @unchecked Sendable {
    struct Running: Sendable {
        let id: UUID
        let brief: String
        let verb: LookupVerb
        let model: String?
        let effort: ReasoningEffort
        let startedAt: Date
    }

    private let lock = NSLock()
    private var running: [Running] = []
    /// Voice is serial, so two cancels never overlap.
    private var quietCancelTurn = false
    private let recorder: SimRecorder
    private let repoPath: String

    init(recorder: SimRecorder, repoPath: String) {
        self.recorder = recorder
        self.repoPath = repoPath
    }

    func seed(_ task: SimScript.RunningTask) {
        let verb = HarnessRegistry.current.resolve(task.harness) ?? HarnessRegistry.current.defaultID
        lock.lock()
        running.append(Running(
            id: UUID(), brief: task.brief, verb: verb, model: task.model,
            effort: task.effort.flatMap(ReasoningEffort.init(rawValue:)) ?? .modelDefault,
            startedAt: Date()))
        lock.unlock()
    }

    func dispatch(_ confirmed: ConfirmedBrief) async throws {
        let toolVerb = confirmed.kind.lookupVerb ?? HarnessRegistry.current.defaultID
        let preference = confirmed.backgroundRoute
        // No board in a scripted run, so the board's agent cannot override the tool's verb.
        let verb = BackgroundRoutePlan.verb(preference: preference, board: nil, tool: toolVerb)
        switch BackgroundRoutePlan.plan(
            preference: preference, verb: verb,
            facts: RouteLaunchCheck.liveFacts
        ) {
        case let .clarify(question):
            await recorder.record("routeRefused", question)
            return
        case let .send(request):
            let fallback = AppSettings.current.dispatchDefaults(for: verb)
            let resolution = AppSettings.current.backgroundModelRoutingMode == .automatic
                ? await JevBackgroundModelRouter.resolve(
                    brief: confirmed.brief, verb: verb, fallback: fallback,
                    request: request, cwd: repoPath)
                : .init(choice: BackgroundRoutePlan.saved(fallback, keeping: request, verb: verb),
                        source: "saved defaults")
            let task = Running(
                id: UUID(), brief: confirmed.brief, verb: verb,
                model: resolution.choice.model, effort: resolution.choice.effort,
                startedAt: Date())
            add(task)
            await recorder.record("dispatch", confirmed.brief, fields: [
                "harness": verb.rawValue,
                "model": resolution.choice.model,
                "effort": resolution.choice.effort.rawValue,
                "permission": resolution.choice.permissionMode.rawValue,
                "source": resolution.source,
                "lane": confirmed.kind.lookupVerb == nil ? "work" : "lookup",
            ])
            await announce(verb: verb, choice: resolution.choice, moving: false)
        }
    }

    /// Calls `AppModel.dispatchAnnouncement` itself, not a copy, so the two wordings agree.
    private func announce(verb: LookupVerb, choice: DispatchChoice, moving: Bool) async {
        await recorder.record(
            "spoken",
            DispatchLauncher.dispatchAnnouncement(verb: verb, choice: choice, moving: moving),
            fields: ["source": "announcement"])
    }

    /// One `reroute` event, not a cancel and a dispatch; a refusal cancels nothing.
    func rerouteBackgroundTask(task: UUID?, to route: BackgroundRoutePreference,
                               operationID: UUID?) async throws {
        let target = task?.uuidString ?? "recent"
        guard !route.isEmpty else {
            await recorder.record("rerouteMissed", target, fields: ["reason": "no route named"])
            return
        }
        let running = snapshot()
        guard let current = task.map({ id in running.first { $0.id == id } }) ?? running.first else {
            await recorder.record("rerouteMissed", target, fields: ["reason": running.isEmpty ? "nothing running" : "task not running"])
            return
        }

        let verb = BackgroundRoutePlan.verb(preference: route, board: nil, tool: current.verb)
        switch BackgroundRoutePlan.plan(preference: route, verb: verb,
                                        facts: RouteLaunchCheck.liveFacts) {
        case let .clarify(question):
            // The task is still running, as in the app.
            await recorder.record("routeRefused", question)
            return
        case let .send(request):
            let fallback = AppSettings.current.dispatchDefaults(for: verb)
            let resolution = await JevBackgroundModelRouter.resolve(
                brief: current.brief, verb: verb, fallback: fallback,
                request: request, cwd: repoPath)
            remove([current.id])
            add(Running(id: UUID(), brief: current.brief, verb: verb,
                        model: resolution.choice.model, effort: resolution.choice.effort,
                        startedAt: Date()))
            await recorder.record("reroute", current.brief, fields: [
                "target": target,
                "fromHarness": current.verb.rawValue,
                "fromModel": current.model ?? "-",
                "fromEffort": current.effort.rawValue,
                "harness": verb.rawValue,
                "model": resolution.choice.model,
                "effort": resolution.choice.effort.rawValue,
                "source": resolution.source,
            ])
            await announce(verb: verb, choice: resolution.choice, moving: true)
        }
    }

    func cancelBackgroundTask(named target: String, quietTurn: Bool) async throws {
        quietCancelTurn = quietTurn
        try await cancelBackgroundTask(named: target)
        quietCancelTurn = false
    }

    func cancelBackgroundTask(named target: String) async throws {
        let tasks = snapshot().map {
            BackgroundTaskTargetResolver.Task(
                id: $0.id, brief: $0.brief, harness: $0.verb,
                model: $0.model, reasoning: $0.effort)
        }
        guard !tasks.isEmpty else {
            await recorder.record("cancelMissed", target, fields: ["reason": "nothing running"])
            return
        }
        switch BackgroundTaskTargetResolver.resolve(target, among: tasks) {
        case let .one(match):
            remove([match.id])
            await recorder.record("cancel", match.brief, fields: [
                "target": target, "harness": match.harness.rawValue,
            ])
            if quietCancelTurn {
                await recorder.record("spoken", BackgroundTaskControl.stoppedLine(brief: match.brief),
                                      fields: ["source": "announcement"])
            }
        case let .ambiguous(matches):
            let normalized = target.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized == "all" || normalized.contains("all task") || normalized.contains("everything") {
                remove(matches.map(\.id))
                for match in matches {
                    await recorder.record("cancel", match.brief, fields: [
                        "target": target, "harness": match.harness.rawValue,
                    ])
                }
                return
            }
            await recorder.record("cancelAmbiguous", target, fields: [
                "candidates": matches.map { String($0.brief.prefix(40)) }.joined(separator: " | "),
            ])
        case .none:
            await recorder.record("cancelMissed", target, fields: ["reason": "no task matched"])
        }
    }

    /// Not `InFlightDigest.summary`: `WorkRun`'s memberwise init is internal to `CanvasCore`. The character budget is not re-implemented.
    func inFlight() -> String? {
        let tasks = snapshot()
        guard !tasks.isEmpty else { return nil }
        let now = Date()
        return tasks.map { task in
            let seconds = max(0, Int(now.timeIntervalSince(task.startedAt).rounded()))
            let harness = task.verb.displayName
            return "send_to_session (\(harness)), running \(seconds)s: \(task.brief)"
        }.joined(separator: "\n")
    }

    /// Synchronous on purpose: `NSLock.lock()` is unavailable from an async context.
    private func add(_ task: Running) {
        lock.lock()
        running.append(task)
        lock.unlock()
    }

    private func snapshot() -> [Running] {
        lock.lock()
        defer { lock.unlock() }
        return running.sorted { $0.startedAt > $1.startedAt }
    }

    private func remove(_ ids: [UUID]) {
        let doomed = Set(ids)
        lock.lock()
        running.removeAll { doomed.contains($0.id) }
        lock.unlock()
    }
}

// MARK: - The script

struct SimScript: Sendable {
    struct RunningTask: Decodable, Sendable {
        let harness: String?
        let brief: String
        let model: String?
        let effort: String?
    }

    struct Turn: Decodable, Sendable {
        let say: String
        let settleMs: Int?
        let timeoutMs: Int?
    }

    private struct Document: Decodable {
        let name: String?
        let repo: String?
        let session: String?
        let running: [RunningTask]?
        let turns: [Turn]
        let expect: [SimExpectation]?
    }

    let name: String
    let repo: String?
    let session: String?
    let running: [RunningTask]
    let turns: [Turn]
    let expect: [SimExpectation]

    static func load(_ url: URL) throws -> SimScript {
        let data = try Data(contentsOf: url)
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            throw SimConfigError.badScript(url.lastPathComponent, "\(error)")
        }
        guard !document.turns.isEmpty else {
            throw SimConfigError.badScript(url.lastPathComponent, "no turns")
        }
        return SimScript(
            name: document.name ?? url.deletingPathExtension().lastPathComponent,
            repo: document.repo,
            session: document.session,
            running: document.running ?? [],
            turns: document.turns,
            expect: document.expect ?? [])
    }
}

// MARK: - Expectations

struct SimExpectation: Decodable, Sendable {
    let kind: String
    let count: Int?
    let turn: Int?
    let harness: String?
    let modelContains: String?
    let effort: String?
    let contains: String?
    let briefContains: String?
    let isValue: String?
    let not: String?

    private enum CodingKeys: String, CodingKey {
        case kind, count, turn, harness, modelContains, effort, contains, briefContains
        case isValue = "is"
        case not
    }

    struct Verdict: Sendable {
        let description: String
        let passed: Bool
        let detail: String
    }

    static func evaluate(_ expectations: [SimExpectation],
                         over events: [SimRecorder.Event]) -> [Verdict] {
        expectations.map { $0.check(events) }
    }

    private func check(_ events: [SimRecorder.Event]) -> Verdict {
        let scoped = turn.map { index in events.filter { $0.turn == index } } ?? events
        switch kind {
        case "dispatch": return count(in: scoped, kinds: ["dispatch"], match: matchesDispatch)
        case "spoken": return count(in: scoped, kinds: ["spoken"], match: matchesText)
        case "confirmation": return count(in: scoped, kinds: ["confirmation"], match: matchesText)
        case "cancel": return count(in: scoped, kinds: ["cancel"], match: matchesCancel)
        // Matches on the destination route and the brief.
        case "reroute": return count(in: scoped, kinds: ["reroute"], match: matchesDispatch)
        case "rerouteMissed": return count(in: scoped, kinds: ["rerouteMissed"], match: matchesText)
        case "outcome": return outcome(in: scoped)
        case "tool": return count(in: scoped, kinds: ["tool"], match: matchesText)
        case "reply": return count(in: scoped, kinds: ["reply"], match: matchesText)
        // A refused route and a manual-mode pending brief are different facts; pair with `{"kind":"dispatch","count":0}`.
        case "routeRefused": return count(in: scoped, kinds: ["routeRefused"], match: matchesText)
        case "dispatchPending": return count(in: scoped, kinds: ["dispatchPending"], match: matchesText)
        case "cancelMissed": return count(in: scoped, kinds: ["cancelMissed"], match: matchesText)
        case "cancelAmbiguous": return count(in: scoped, kinds: ["cancelAmbiguous"], match: matchesText)
        default:
            return Verdict(description: describe(), passed: false, detail: "unknown expectation kind \"\(kind)\"")
        }
    }

    private func count(in events: [SimRecorder.Event], kinds: Set<String>,
                       match: (SimRecorder.Event) -> Bool) -> Verdict {
        let matched = events.filter { kinds.contains($0.kind) && match($0) }
        // No `count` means "at least one".
        let wanted = count
        let passed = wanted.map { matched.count == $0 } ?? !matched.isEmpty
        let sample = matched.first.map { " e.g. \"\(SimRecorder.oneLine($0.text).prefix(60))\"" } ?? ""
        return Verdict(
            description: describe(), passed: passed,
            detail: "\(matched.count) matching \(kind) event(s)\(sample)")
    }

    private func outcome(in events: [SimRecorder.Event]) -> Verdict {
        let outcomes = events.filter { $0.kind == "outcome" }.map(\.text)
        if let not {
            let passed = !outcomes.contains(not)
            return Verdict(description: describe(), passed: passed,
                           detail: "outcomes: \(outcomes.joined(separator: ", "))")
        }
        if let isValue {
            let passed = outcomes.contains(isValue)
            return Verdict(description: describe(), passed: passed,
                           detail: "outcomes: \(outcomes.joined(separator: ", "))")
        }
        let passed = count.map { outcomes.count == $0 } ?? !outcomes.isEmpty
        return Verdict(description: describe(), passed: passed,
                       detail: "outcomes: \(outcomes.joined(separator: ", "))")
    }

    private func matchesDispatch(_ event: SimRecorder.Event) -> Bool {
        if let harness, event.fields["harness"] != harness { return false }
        if let modelContains, !contains(event.fields["model"] ?? "", modelContains) { return false }
        if let effort, event.fields["effort"] != effort { return false }
        if let briefContains, !contains(event.text, briefContains) { return false }
        return true
    }

    private func matchesCancel(_ event: SimRecorder.Event) -> Bool {
        if let harness, event.fields["harness"] != harness { return false }
        if let briefContains, !contains(event.text, briefContains) { return false }
        if let contains = self.contains, !self.contains(event.text, contains) { return false }
        return true
    }

    private func matchesText(_ event: SimRecorder.Event) -> Bool {
        if let contains, !self.contains(event.text, contains) { return false }
        if let briefContains, !self.contains(event.fields["brief"] ?? event.text, briefContains) { return false }
        return true
    }

    private func contains(_ haystack: String, _ needle: String) -> Bool {
        haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private func describe() -> String {
        var parts = [kind]
        if let turn { parts.append("turn=\(turn)") }
        if let count { parts.append("count=\(count)") }
        if let harness { parts.append("harness=\(harness)") }
        if let modelContains { parts.append("model~\(modelContains)") }
        if let effort { parts.append("effort=\(effort)") }
        if let contains { parts.append("contains~\(contains)") }
        if let briefContains { parts.append("brief~\(briefContains)") }
        if let isValue { parts.append("is=\(isValue)") }
        if let not { parts.append("not=\(not)") }
        return parts.joined(separator: " ")
    }
}

// MARK: - Configuration

enum SimConfigError: Error, LocalizedError {
    case helpRequested
    case missingValue(String)
    case unknownFlag(String)
    case noScripts
    case badScript(String, String)

    var message: String {
        switch self {
        case .helpRequested: return "help"
        case let .missingValue(flag): return "\(flag) needs a value"
        case let .unknownFlag(flag): return "unknown flag \(flag)"
        case .noScripts: return "give at least one --script"
        case let .badScript(name, reason): return "\(name) is not a usable script — \(reason)"
        }
    }

    var errorDescription: String? { message }
}

struct SimConfig: Sendable {
    var scripts: [String] = []
    var repoPath = FileManager.default.currentDirectoryPath
    var outputURL: URL?
    var settleMilliseconds = 1_500
    var timeoutMilliseconds = 60_000
    var trace = true

    struct NamedScript: Sendable {
        let url: URL
        /// Only scripts found by expanding a directory may be skipped.
        let fromDirectory: Bool
    }

    /// In name order so a run is repeatable.
    func scriptURLs() throws -> [NamedScript] {
        var urls: [NamedScript] = []
        for path in scripts {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                throw SimConfigError.badScript(path, "no such file")
            }
            if isDirectory.boolValue {
                let contents = try FileManager.default.contentsOfDirectory(
                    at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
                urls += contents.filter { $0.pathExtension == "json" }
                    .sorted { $0.path < $1.path }
                    .map { NamedScript(url: $0, fromDirectory: true) }
            } else {
                urls.append(NamedScript(url: URL(fileURLWithPath: path), fromDirectory: false))
            }
        }
        return urls
    }

    static func parse(_ args: [String]) throws -> SimConfig {
        var config = SimConfig()
        var index = 0
        func next(_ flag: String) throws -> String {
            index += 1
            guard index < args.count else { throw SimConfigError.missingValue(flag) }
            return args[index]
        }
        while index < args.count {
            let flag = args[index]
            switch flag {
            case "--script": config.scripts.append(try next(flag))
            case "--out": config.outputURL = URL(fileURLWithPath: try next(flag))
            case "--repo": config.repoPath = try next(flag)
            case "--settle-ms": config.settleMilliseconds = Int(try next(flag)) ?? 1_500
            case "--timeout-ms": config.timeoutMilliseconds = Int(try next(flag)) ?? 60_000
            case "--no-trace": config.trace = false
            case "--help", "-h": throw SimConfigError.helpRequested
            default: throw SimConfigError.unknownFlag(flag)
            }
            index += 1
        }
        guard !config.scripts.isEmpty else { throw SimConfigError.noScripts }
        return config
    }

    static let usage = """
    swift run CanvasMac sim --script <file.json> [options]

      --script <path>     a script file, or a directory of .json scripts. Repeatable;
                          each script runs in a fresh pipeline.
      --out <path.json>   write the full ledger (every script, every event) here
      --repo <path>       repository the credential and context are read from,
                          unless the script names its own (default: cwd)
      --settle-ms <n>     a turn is over after this long with no new frame (default: 1500)
      --timeout-ms <n>    the longest one turn may take (default: 60000)
      --no-trace          do not turn on ModelTrace for the run

    Needs an LLM credential (CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY, from
    the repo's .env or the environment), or a configured custom endpoint. See
    docs/sim-check.md for the script schema and every expectation kind.
    """
}
