#if DEBUG
import AppKit
import Base
import Foundation
import Runtime
import Stage
import Work
import WebKit

/// Runs a scenario case in the live app (`docs/scenario-runner.md`). Exit 0 all waits met, 1 a step failed, 2 could not start.
@MainActor
final class ScenarioRunner {
    static var exitCode: Int32?
    private static var running: ScenarioRunner?

    static func start(app: AppModel) {
        guard let configuration = ScenarioLaunch.current, running == nil else { return }
        let runner = ScenarioRunner(app: app, configuration: configuration)
        running = runner
        Task { @MainActor in await runner.run() }
    }

    private let app: AppModel
    private let configuration: ScenarioLaunch.Configuration
    private var scenario: ScenarioCase { configuration.scenario }
    private let events: ScenarioEvents
    private let voice: ScriptedVoice
    private let started = Date()
    private var boardID: UUID?
    private var session: AgentSession?
    private var islandsSeen: [String: (revision: Int, text: String)] = [:]
    private var latestIsland: String?
    private var islandTypes: [String: String] = [:]
    private var latestAnswerIsland: String?
    private var baselining = false
    private var stepRecords: [[String: Any]] = []
    private var timeouts: [String] = []
    private var matchedEvent: ScenarioEvents.Event?
    private let recorder = ScenarioWindowRecorder()
    private var recordingStopped = false
    private var stepMarks: [(number: Int, at: Date, text: String)] = []
    /// Time the Mac slept does not count against a step's limit.
    private var sleepMeter = SleepMeter()
    /// A closed lid on battery still sleeps; `SleepMeter` covers that.
    private var noIdleSleep: NSObjectProtocol?
    private let recording = ProcessInfo.processInfo.environment["SCENARIO_RECORD"] != "0"

    private init(app: AppModel, configuration: ScenarioLaunch.Configuration) {
        self.app = app
        self.configuration = configuration
        events = ScenarioEvents(packRules: ScenarioEvents.packRules(configuration.scenario))
        voice = ScriptedVoice(input: configuration.scenario.input, signals: events.signals)
    }

    // MARK: - The run

    private func run() async {
        AppSettings.setTelemetryEnabled(false)
        noIdleSleep = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled], reason: "scenario run")
        events.attach()
        voice.install()
        Trace.line("scenario: start case=\(scenario.id) input=\(scenario.input.rawValue) "
                   + "board_folder=\(configuration.boardFolder.path)")

        if let reason = await prepareBoardAndTalk() {
            Trace.line("scenario: setup failed: \(reason)")
            await finish(code: 2, error: reason)
            return
        }

        var index = 0
        var code: Int32 = 0
        var lastInput = Date()
        while index < scenario.steps.count {
            let step = scenario.steps[index]
            let result = await perform(step, lastInput: &lastInput)
            if result.passed {
                index += 1
                continue
            }
            code = 1
            timeouts.append("step \(step.index + 1): \(result.reason)")
            guard result.timedOut, step.continueOnTimeout,
                  // A missed wait is dropped, but the next step with input still runs.
                  let next = scenario.steps[(index + 1)...].firstIndex(where: { $0.hasInput }) else {
                Trace.line("scenario: case ends at step \(step.index + 1): \(result.reason)")
                break
            }
            for skipped in scenario.steps[(index + 1)..<next] {
                stepRecords.append(["step": skipped.index + 1, "verb": skipped.verb,
                                    "result": "skipped", "reason": "after a timeout in step \(step.index + 1)"])
            }
            index = next
        }
        await finish(code: code, error: nil)
    }

    private func prepareBoardAndTalk() async -> String? {
        let template = Board.headless(name: "Scenario \(scenario.id)", cwd: configuration.boardFolder.path,
                                      agent: AppSettings.baseHarness)
        let board = app.createBoard(name: template.name, cwd: template.cwd, target: template.target,
                                    source: "scenario")
        app.selectedSessionID = board.id.uuidString
        boardID = board.id
        Trace.line("scenario: board made id=\(board.id.uuidString.prefix(8)) cwd=\(board.cwd)")
        seedPrelude(board)

        guard await until(seconds: 60, { self.app.canvasRegistry.coordinator(for: board.id) != nil }) else {
            return "the board's canvas did not open in 60 s"
        }
        if let inView = scenario.prelude?["in_view"] as? String {
            let shown = await until(seconds: 30, { self.app.canvasRegistry.coordinator(for: board.id)?.canvas.reveal(inView) == true })
            Trace.line("scenario: prelude in view \(inView) shown=\(shown)")
        }
        if !recording { ScenarioWebViews.keepPaintingWhenHidden() }
        await startRecording()
        guard await until(seconds: 600, {
            if case .ready = self.app.voice.conversationReadiness { return true }
            return false
        }) else {
            return "the voice was not ready in 600 s (\(app.voice.conversationReadiness))"
        }
        guard let session = app.session(for: board) else { return "the board has no session" }
        self.session = session
        if let failure = voice.prepareMicrophone() { return failure }
        await app.voice.startConversation(session: session, repoPath: session.cwd)
        guard await until(seconds: 180, { self.app.voice.conversation.status == .live }) else {
            return "Talk did not go live in 180 s (status \(app.voice.conversation.status))"
        }
        muteIfAsked()
        baselining = true
        pollIslands()
        baselining = false
        Trace.line("scenario: talk live islands_before=\(islandsSeen.count)")
        return nil
    }

    /// Writes the case's earlier conversation, islands and sketch into the board's journal, before Talk starts.
    private func seedPrelude(_ board: Board) {
        guard let prelude = scenario.prelude, let journal = app.journal else { return }
        let turns = (prelude["turns"] as? [[String: Any]]) ?? []
        var at = Date().addingTimeInterval(-Double(turns.count + 1))
        var lastTurnID: Int64 = 0
        for turn in turns {
            guard let text = turn["text"] as? String else { continue }
            let speaker = JournalEvent.Speaker(rawValue: turn["speaker"] as? String ?? "") ?? .user
            let event = try? journal.append(JournalEvent(at: at, sessionID: board.sessionID, boardID: board.id,
                                                         kind: .turn(speaker: speaker, text: text)))
            lastTurnID = event?.id ?? lastTurnID
            at = at.addingTimeInterval(1)
        }
        if let summary = prelude["summary"] as? String, lastTurnID > 0 {
            _ = try? journal.append(JournalEvent(at: at, sessionID: board.sessionID, boardID: board.id,
                kind: .conversationSummary(ConversationSummary(text: summary, coversThroughEventID: lastTurnID,
                                                               generatedAt: at))))
        }
        let islands = (prelude["islands"] as? [[String: Any]]) ?? []
        for island in islands {
            guard let id = island["objectID"] as? String, let json = island["objectJSON"] as? String else { continue }
            let payload = CanvasEventPayload(objectID: id, objectJSON: json, revision: island["revision"] as? Int ?? 0,
                                             author: island["author"] as? String ?? "model")
            _ = try? journal.append(JournalEvent(at: at, sessionID: board.sessionID, boardID: board.id,
                                                 kind: .canvasObjectCreated(payload)))
        }
        Trace.line("scenario: prelude seeded turns=\(turns.count) summary=\(prelude["summary"] is String) islands=\(islands.count)")
    }

    // MARK: - One step

    private struct StepResult {
        let passed: Bool
        let timedOut: Bool
        let reason: String
    }

    private func perform(_ step: ScenarioCase.Step, lastInput: inout Date) async -> StepResult {
        let stepStart = Date()
        let number = step.index + 1
        let sleptBefore = sleepMeter.sample()
        matchedEvent = nil
        let skipNames = (step.raw["skip_if_seen"] as? [String])
            ?? (step.raw["skip_if_seen"] as? String).map { [$0] } ?? []
        if !skipNames.isEmpty {
            tick()
            let skipSince = (step.raw["skip_since"] as? String) == "last_input" ? lastInput : started
            if let seen = skipNames.first(where: { events.first($0, since: skipSince, step: step) != nil }) {
                Trace.line("scenario: step \(number) skipped: \(seen) already seen")
                stepRecords.append(["step": number, "verb": step.verb, "result": "skipped",
                                    "reason": "skip_if_seen \(seen)", "started_s": seconds(stepStart)])
                return StepResult(passed: true, timedOut: false, reason: "")
            }
        }
        Trace.line("scenario: step \(number) \(step.verb) wait=\(step.wait ?? "none") limit=\(Int(step.limit))s")
        var record: [String: Any] = ["step": number, "verb": step.verb,
                                     "started_s": seconds(stepStart), "limit_s": step.limit]
        if let say = step.say { record["say"] = say }
        if let wait = step.wait { record["wait"] = wait }

        var result: StepResult
        var reopenFailure: String?
        if step.say != nil, app.voice.conversation.status != .live {
            reopenFailure = await reopenConversation()
            if reopenFailure == nil { record["reopened_conversation"] = true }
        }
        if step.say != nil, reopenFailure == nil {
            if step.interrupts {
                record["interrupt"] = true
                events.drain()
                Trace.line("scenario: step \(number) say: interrupt=true; said over what is playing "
                           + "(reply open=\(events.replyOpenAtInterruption), speech playing=\(app.voice.scenarioSpeechPlaying), "
                           + "walk in progress=\(events.walkInProgress))")
            } else {
                record["speech_stop_wait_ms"] = await waitForSpeechToStop(step: number)
            }
        }
        // The limit starts when input goes in, after any wait for Canvas to stop speaking.
        let inputStart = Date()
        stepMarks.append((number, inputStart, Self.subtitle(for: step)))
        if let reopenFailure {
            result = StepResult(passed: false, timedOut: false, reason: reopenFailure)
        } else if step.hasInput, let failure = await act(step) {
            result = StepResult(passed: false, timedOut: false, reason: failure)
        } else {
            if step.hasInput {
                lastInput = Date()
                record["input_s"] = seconds(lastInput)
            }
            let since = (step.raw["since"] as? String) == "run_start" ? started : lastInput
            result = await wait(for: step, since: since, stepStart: inputStart)
            if result.timedOut, let pace = step.paceSeconds {
                record["paced"] = true
                result = StepResult(passed: true, timedOut: false,
                                    reason: "paced: the person spoke again after \(Int(pace)) s")
            }
        }
        let stepEnd = Date()
        tick()
        record["ended_s"] = seconds(stepEnd)
        record["seconds"] = round1(stepEnd.timeIntervalSince(stepStart))
        let sleptInStep = sleepMeter.sample() - sleptBefore
        if sleptInStep >= 1 { record["mac_slept_s"] = round1(sleptInStep) }
        record["result"] = result.passed ? "pass" : (result.timedOut ? "timeout" : "failed")
        if !result.reason.isEmpty { record["reason"] = result.reason }
        await recordStep(step, from: stepStart, to: stepEnd, into: &record)
        do {
            let folder = configuration.out.appendingPathComponent(String(format: "%02d", number), isDirectory: true)
            if let failure = await ScenarioWindowRecorder.screenshot(to: folder.appendingPathComponent("screen.png")) {
                Trace.line("scenario: step \(number) screen.png not taken: \(failure)")
            } else {
                record["screen_png"] = true
            }
            if let whiteboard = record["whiteboard"] as? String {
                let probe = await ScenarioWebViews.paintProbe(islandID: whiteboard)
                record["whiteboard_paint"] = probe
                Trace.line("scenario: step \(number) whiteboard paint \(probe)")
            }
        }
        stepRecords.append(record)
        Trace.line("scenario: step \(number) \(record["result"]!) \(result.reason)")
        return result
    }

    /// The app stops Talk after 60 s of silence; the runner presses Talk again like a person would.
    private func reopenConversation() async -> String? {
        guard let session else { return "no conversation is running (the board has no session)" }
        _ = await until(seconds: 15, { self.app.voice.conversation.status != .stopping })
        if [.idle, .failed].contains(app.voice.conversation.status) {
            await app.voice.toggleConversation(session: session, repoPath: session.cwd)
        }
        guard await until(seconds: 15, {
            self.app.voice.conversation.status == .live && self.app.voice.conversation.state == .listening
        }) else {
            return "no conversation is running (reopening Talk did not reach listening in 15 s; "
                + "status \(app.voice.conversation.status))"
        }
        muteIfAsked()
        events.emit("conversation_reopened")
        Trace.line("scenario: conversation had stopped; reopened")
        return nil
    }

    /// Waits for the reply's `tts_stopped` (else the next line reads as barge-in) and for the speech queue and walk to go quiet (walk captions bypass the pipeline).
    private static let speechStopLimit: TimeInterval = 150
    private static let quietSeconds: TimeInterval = 1.5
    private static let walkQuietSeconds: TimeInterval = 5

    private func waitForSpeechToStop(step number: Int) async -> Int {
        let start = Date()
        events.drain()
        let replyOpen = events.replyOpenAtInterruption
        let playing = app.voice.scenarioSpeechPlaying
        let walking = events.walkInProgress
        func ago(_ name: String) -> String {
            events.events.last(where: { $0.name == name })
                .map { "\(Int((start.timeIntervalSince($0.at) * 1000).rounded())) ms ago" } ?? "never"
        }
        let state = "reply open=\(replyOpen) (tts_stopped \(ago("tts_stopped")), tts_started \(ago("tts_started"))), "
            + "speech playing=\(playing), walk in progress=\(walking)"
        guard replyOpen || playing || walking else {
            Trace.line("scenario: step \(number) say: nothing is speaking (\(state)); no wait")
            return 0
        }
        Trace.line("scenario: step \(number) say: waiting for Canvas to stop speaking (\(state))")
        var deadline = start.addingTimeInterval(Self.speechStopLimit)
        var slept = sleepMeter.sample()
        var quietSince: Date?
        var outcome = "timed out after \(Int(Self.speechStopLimit)) s; saying the line anyway"
        while Date() < deadline || extendForSleep(&deadline, slept: &slept, number: number) {
            tick()
            if events.replyOpenAtInterruption || app.voice.scenarioSpeechPlaying {
                quietSince = nil
            } else {
                let since = quietSince ?? Date()
                quietSince = since
                let quiet = Date().timeIntervalSince(since)
                if quiet >= Self.quietSeconds, !events.walkInProgress {
                    outcome = "stopped"
                    break
                }
                if quiet >= Self.walkQuietSeconds {
                    outcome = "quiet for \(Int(Self.walkQuietSeconds)) s with the walk not reported ended"
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
            _ = extendForSleep(&deadline, slept: &slept, number: number)
        }
        let waited = Int((Date().timeIntervalSince(start) * 1000).rounded())
        Trace.line("scenario: step \(number) say: waited \(waited) ms; \(outcome)")
        return waited
    }

    private func act(_ step: ScenarioCase.Step) async -> String? {
        if let line = step.say { return await voice.say(line, voice: app.voice) }
        if let text = step.paste { return paste(text) }
        if let file = step.dropFile { return drop(file) }
        if let target = step.click { return click(target, params: step.raw["params"]) }
        if let input = step.experiment { return await experiment(input) }
        if step.endTalk { return await endTalk() }
        return nil
    }

    private func endTalk() async -> String? {
        guard app.voice.conversation.status == .live else {
            Trace.line("scenario: end_talk: Talk was not live (\(app.voice.conversation.status)); nothing to stop")
            return nil
        }
        await app.voice.stopConversation(reason: "scenario_end_talk")
        guard await until(seconds: 15, { [.idle, .failed].contains(self.app.voice.conversation.status) }) else {
            return "end_talk: Talk did not stop in 15 s (status \(app.voice.conversation.status))"
        }
        Trace.line("scenario: end_talk: Talk stopped")
        return nil
    }

    private func experiment(_ input: [String: Any]) async -> String? {
        guard let webView = ScenarioWebViews.view(for: "island-main"),
              let data = try? JSONSerialization.data(withJSONObject: input),
              let json = String(data: data, encoding: .utf8) else { return "No live example controls" }
        let script = """
        (() => {
          const request = \(json);
          const panel = document.querySelector('section[aria-label="Example controls"]');
          if (!panel) return 'No example controls on the page';
          if (request.action) {
            const button = [...panel.querySelectorAll('button')].find(b => b.textContent.toLowerCase() === request.action);
            if (!button || button.disabled) return 'Example action unavailable';
            button.click(); return null;
          }
          const inputs = [...panel.querySelectorAll('input,select')];
          const control = request.label ? inputs.find(x => x.getAttribute('aria-label') === request.label) : inputs[request.index || 0];
          if (!control) return 'Example input unavailable';
          const proto = control.tagName === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
          const old = control.value;
          const value = request.next ? (control.tagName === 'SELECT' ? String((Number(old)+1)%control.options.length) : (Number(old) === Number(control.max) ? control.min : control.max)) : String(request.value);
          Object.getOwnPropertyDescriptor(proto, 'value').set.call(control,value);
          control._valueTracker?.setValue(old);
          control.dispatchEvent(new Event(control.tagName === 'SELECT' ? 'change' : 'input', {bubbles:true}));
          return null;
        })();
        """
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                continuation.resume(returning: error?.localizedDescription ?? (value as? String))
            }
        }
    }

    /// The person's clipboard text is put back afterwards.
    private func paste(_ text: String) -> String? {
        guard let boardID else { return "no board" }
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        app.paste(boardID: boardID)
        Trace.line("scenario: paste chars=\(text.count)")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        return nil
    }

    private func drop(_ file: String) -> String? {
        guard let boardID else { return "no board" }
        let url = scenario.resolve(file.hasPrefix("fixtures/") || file.hasPrefix("/") ? file : "fixtures/\(file)")
        guard FileManager.default.fileExists(atPath: url.path) else { return "drop_file \(url.path) does not exist" }
        let ext = url.pathExtension.lowercased()
        let images: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "webp", "bmp"]
        guard ext == "pdf" || images.contains(ext) else {
            return "not supported yet: the board's drop path takes only PDFs and images, not .\(ext)"
        }
        app.dropImage(at: url, boardID: boardID)
        Trace.line("scenario: drop \(url.lastPathComponent)")
        return nil
    }

    /// `"<island id or prefix>#<action type>[:<message>]"`, delivered through the island's page bridge as a real click is.
    private func click(_ target: String, params: Any? = nil) -> String? {
        guard let boardID, let coordinator = app.canvasRegistry.coordinator(for: boardID) else { return "no board" }
        let parts = target.split(separator: "#", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            return "click must be \"<island>#<action>[:<message>]\", not \"\(target)\""
        }
        let actionParts = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
        let ids = coordinator.document.objects.values.filter { $0.island != nil }.map(\.id)
        let wanted = parts[0].lowercased()
        // With no loop card nothing is pressed and the wait times out.
        if wanted == "loop" {
            let loopID = ids.first(where: { $0.lowercased().hasPrefix("agentrun-") })
                ?? ids.first(where: { $0.lowercased().hasPrefix("brainstorm-") })
            guard let loopID else {
                Trace.line("scenario: click loop no loop card on the board; nothing pressed")
                return nil
            }
            return click(loopID + "#" + parts[1], params: params)
        }
        guard let islandID = ids.first(where: { $0.lowercased() == wanted })
                ?? ids.first(where: { $0.lowercased().hasPrefix(wanted) })
                ?? ids.first(where: { $0.lowercased().contains(wanted) }) else {
            return "no island matches \"\(parts[0])\" (islands: \(ids.joined(separator: ", ")))"
        }
        guard let host = coordinator.hosts.existingHost(for: islandID) else {
            return "not supported yet: island \(islandID) has no live page to click"
        }
        var paramsJSON = "{}"
        if let text = params as? String, !text.isEmpty {
            paramsJSON = text
        } else if let params, JSONSerialization.isValidJSONObject(params),
                  let data = try? JSONSerialization.data(withJSONObject: params) {
            paramsJSON = String(decoding: data, as: UTF8.self)
        }
        var actionType = actionParts[0]
        var message = actionParts.count > 1 ? actionParts[1] : ""
        if actionType == "answer_current" {
            guard let pick = Self.loopPick(islandID: islandID, boardID: boardID, mode: message) else {
                Trace.line("scenario: click answer_current island=\(islandID) no open question; nothing pressed")
                return nil
            }
            actionType = "continue_conversation"
            message = LoopClick.answerWords(question: pick.id, value: pick.value)
            Trace.line("scenario: click answer_current island=\(islandID) question=\(pick.id) "
                       + "mode=\(pick.mode) value=\(pick.value)")
        }
        host.handle(inbound: .action(actionType: actionType, paramsJSON: paramsJSON, message: message))
        Trace.line("scenario: click island=\(islandID) action=\(actionType)")
        return nil
    }

    /// The option to press: the recommendation, or with `mode` "other" the first that is not. Nil when no loop question is open.
    private static func loopPick(islandID: String, boardID: UUID,
                                 mode: String) -> (id: String, value: String, mode: String)? {
        func pick<P: LoopPack>(_ pack: P) -> (id: String, value: String, mode: String)? {
            guard pack.planReady else { return nil }
            let asked = pack.askedID.flatMap { pack.question($0) }.flatMap { $0.isOpen ? $0 : nil }
            guard let question = asked ?? pack.nextQuestion else { return nil }
            if mode == "other", let other = LoopCard.options(question)
                .first(where: { QuestionLoop.fold($0) != QuestionLoop.fold(question.recommended) }) {
                return (question.id, other, "other")
            }
            return (question.id, question.recommended, "recommended")
        }
        if islandID.hasPrefix("agentrun-") {
            return AgentRunStore.shared.session(board: boardID).flatMap { pick($0) }
        }
        return BrainstormStore.shared.session(board: boardID).flatMap { pick($0) }
    }

    private func wait(for step: ScenarioCase.Step, since: Date, stepStart: Date) async -> StepResult {
        guard let name = step.wait else { return StepResult(passed: true, timedOut: false, reason: "") }
        var deadline = stepStart.addingTimeInterval(step.limit)
        var slept = sleepMeter.sample()
        while Date() < deadline || extendForSleep(&deadline, slept: &slept, step: step) {
            tick()
            if name == "idle" {
                let quietSince = max(events.lastActivity, stepStart)
                if Date().timeIntervalSince(quietSince) >= step.idleSeconds, !app.voice.scenarioSpeechPlaying {
                    return StepResult(passed: true, timedOut: false, reason: "")
                }
            } else if let event = events.first(name, since: since, step: step) {
                matchedEvent = event
                Trace.line("scenario: event \(name) after \(round1(event.at.timeIntervalSince(since))) s")
                return StepResult(passed: true, timedOut: false, reason: "")
            }
            try? await Task.sleep(for: .milliseconds(100))
            _ = extendForSleep(&deadline, slept: &slept, step: step)
        }
        var label = name
        if let frame = step.frame { label += " \(frame)" }
        if let kind = step.kind { label += " kind=\(kind)" }
        return StepResult(passed: false, timedOut: true, reason: "waited for \(label)")
    }

    private func extendForSleep(_ deadline: inout Date, slept: inout TimeInterval, step: ScenarioCase.Step) -> Bool {
        extendForSleep(&deadline, slept: &slept, number: step.index + 1)
    }

    private func extendForSleep(_ deadline: inout Date, slept: inout TimeInterval, number: Int) -> Bool {
        let now = sleepMeter.sample()
        let more = now - slept
        slept = now
        guard more >= 1 else { return false }
        deadline = deadline.addingTimeInterval(more)
        Trace.line("scenario: step \(number) the Mac slept \(Int(more.rounded())) s; "
                   + "the step's limit moves on by as much")
        return true
    }

    // MARK: - The clock

    private func tick() {
        events.drain()
        pollIslands()
        muteIfAsked()
    }

    private func pollIslands() {
        guard let boardID, let coordinator = app.canvasRegistry.coordinator(for: boardID) else { return }
        for object in coordinator.document.objects.values {
            guard let island = object.island, island.islandType != "debug" else { continue }
            let text = island.document?.text ?? ""
            let sections = ScenarioEvents.sections(in: text).joined(separator: ",")
            islandTypes[object.id] = island.islandType
            let changed = islandsSeen[object.id].map { $0.revision != object.revision || $0.text != text } ?? true
            if !baselining, changed, Self.isAnswer(type: island.islandType) { latestAnswerIsland = object.id }
            if baselining {
                islandsSeen[object.id] = (object.revision, text)
                continue
            }
            if let seen = islandsSeen[object.id] {
                guard seen.revision != object.revision || seen.text != text else { continue }
                islandsSeen[object.id] = (object.revision, text)
                latestIsland = object.id
                events.emit("island_updated", ["island": object.id, "type": island.islandType,
                                               "revision": "\(object.revision)", "sections": sections])
            } else {
                islandsSeen[object.id] = (object.revision, text)
                latestIsland = object.id
                events.emit("island_opened", ["island": object.id, "type": island.islandType,
                                              "title": object.label ?? "", "sections": sections])
            }
        }
    }

    /// Not while recording: the recording takes audio after the mixer, so it would record silence.
    private func muteIfAsked() {
        guard !configuration.speakers, !recorder.isRecording else { return }
        VoiceModel.scenarioSetOutputVolume(0)
    }

    // MARK: - Recording

    private func recordStep(_ step: ScenarioCase.Step, from start: Date, to end: Date,
                            into record: inout [String: Any]) async {
        let folder = configuration.out.appendingPathComponent(String(format: "%02d", step.index + 1),
                                                             isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inWindow = { (at: Date) in at >= start && at <= end }

        var paragraphs: [String] = []
        var reply = ""
        for entry in events.spoken where inWindow(entry.at) {
            if entry.line {
                if !reply.isEmpty { paragraphs.append(reply); reply = "" }
                paragraphs.append(entry.text)
            } else {
                reply += reply.isEmpty || reply.hasSuffix(" ") || entry.text.hasPrefix(" ") ? entry.text : " " + entry.text
            }
        }
        if !reply.isEmpty { paragraphs.append(reply) }
        let spoken = paragraphs.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        write(spoken + (spoken.isEmpty ? "" : "\n"), to: folder.appendingPathComponent("spoken.txt"))

        let trace = events.traceLines.filter { inWindow($0.at) }
            .map { String(format: "%8.2f ", $0.at.timeIntervalSince(started)) + $0.line }
            .joined(separator: "\n")
        write(trace + "\n", to: folder.appendingPathComponent("trace.log"))

        let stepEvents = events.events.filter { inWindow($0.at) }
        var eventJSON: [[String: Any]] = stepEvents.map {
            ["event": $0.name, "t": seconds($0.at), "t_step": round1($0.at.timeIntervalSince(start)),
             "fields": $0.fields]
        }
        // A wait matches from the last input on, so its event can predate the step.
        if let matched = matchedEvent, !inWindow(matched.at) {
            eventJSON.insert(["event": matched.name, "t": seconds(matched.at),
                              "t_step": round1(matched.at.timeIntervalSince(start)),
                              "fields": matched.fields, "matched_before_step": true], at: 0)
        }
        if let matched = matchedEvent {
            record["matched"] = matched.name
            record["matched_s"] = seconds(matched.at)
        }
        writeJSON(eventJSON, to: folder.appendingPathComponent("events.json"))
        if let transcript = stepEvents.last(where: { $0.name == "transcript" })?.fields["text"] {
            record["heard"] = transcript
        }

        var touched: [String] = []
        for event in stepEvents where event.name == "island_opened" || event.name == "island_updated" {
            if let id = event.fields["island"], !touched.contains(id) { touched.append(id) }
        }
        if touched.isEmpty, let latestIsland { touched = [latestIsland] }
        writeJSON(islandStatements(touched), to: folder.appendingPathComponent("island.json"))

        if let boardID, let exampleRecord = app.whiteboardScripts.record(board: boardID.uuidString) {
            var object = exampleRecord.jsonObject
            object["trace"] = exampleRecord.traceSummary
            writeJSON(object, to: folder.appendingPathComponent("record.json"))
            record["record"] = true
        }

        // Never the activity island; the whiteboard gets its own picture when the step drew on or walked it.
        let named = stepEvents.filter { !$0.name.hasPrefix("island_") }.compactMap { $0.fields["island"] }
        let pictured = named.last(where: isAnswerIsland)
            ?? touched.last(where: isAnswerIsland)
            ?? latestAnswerIsland
        if let pictured {
            record["island"] = pictured
            if await snapshot(islandID: pictured, to: folder.appendingPathComponent("island.png")) {
                record["island_png"] = true
            }
        }
        // A layout move alone bumps the revision and does not count.
        let drawn = stepEvents.filter { event in
            guard let id = event.fields["island"], islandTypes[id] == "excalidraw" else { return false }
            if event.name == "island_scene" { return (Int(event.fields["bytes"] ?? "") ?? 0) > 2 }
            return !event.name.hasPrefix("island_")
        }.compactMap { $0.fields["island"] }
        if let board = drawn.last {
            record["whiteboard"] = board
            if await snapshot(islandID: board, to: folder.appendingPathComponent("whiteboard.png")) {
                record["whiteboard_png"] = true
            }
        }
        Trace.line("scenario: step \(step.index + 1) pictures island=\(pictured ?? "none") "
                   + "whiteboard=\(record["whiteboard"] as? String ?? "none") named=\(named.joined(separator: ",")) "
                   + "touched=\(touched.joined(separator: ","))")
    }

    private static func isAnswer(type: String) -> Bool {
        !["activity", "excalidraw", "debug"].contains(type)
    }

    private func isAnswerIsland(_ id: String) -> Bool {
        islandTypes[id].map(Self.isAnswer) ?? false
    }

    /// Replayed from the run's journal, not read off the screen.
    private func islandStatements(_ ids: [String]) -> [String: Any] {
        guard let boardID, let journal = app.journal,
              let replayed = try? CanvasReplay.state(from: journal.events(boardID: boardID)) else {
            return ["error": "the journal could not be read", "islands": []]
        }
        let islands: [[String: Any]] = ids.compactMap { id in
            guard let object = replayed.objects[id], let island = object.island else { return nil }
            let text = island.document?.text ?? ""
            let statements: [[String: String]] = text.split(separator: "\n").compactMap { line in
                let line = String(line)
                guard let statement = OpenUILang.statementID(of: line) else { return nil }
                return ["id": statement, "line": line]
            }
            var entry: [String: Any] = ["id": id, "type": island.islandType, "title": object.label ?? "",
                    "revision": island.document?.revision ?? object.revision,
                    "status": island.document.map { "\($0.status)" } ?? "none",
                    "sections": ScenarioEvents.sections(in: text),
                    "statements": statements, "text": text]
            // Its visible text lets a judge read the picture; otherwise only the title is recorded.
            if island.islandType == "excalidraw" {
                let lines = Self.whiteboardText(island: id, scene: island.scene, objects: Array(replayed.objects.values))
                entry["whiteboard_text"] = lines
                if text.isEmpty { entry["text"] = lines.joined(separator: "\n") }
            }
            return entry
        }
        return ["islands": islands, "source": "journal"]
    }

    static func whiteboardText(island: String, scene: IslandScene?, objects: [CanvasObject]) -> [String] {
        var found: [(y: Double, x: Double, text: String)] = []
        if let data = scene?.elementsJSON.data(using: .utf8),
           let elements = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            for element in elements where element["type"] as? String == "text" && element["isDeleted"] as? Bool != true {
                let text = ((element["text"] as? String) ?? (element["originalText"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                found.append(((element["y"] as? Double) ?? 0, (element["x"] as? Double) ?? 0, text))
            }
        }
        if found.isEmpty {
            func inside(_ object: CanvasObject) -> Bool {
                var parent = object.parentID
                var seen = 0
                while let id = parent, seen < 16 {
                    if id == island { return true }
                    parent = objects.first(where: { $0.id == id })?.parentID
                    seen += 1
                }
                return false
            }
            for object in objects where !object.hidden && object.island == nil && inside(object) {
                guard let label = object.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty
                else { continue }
                found.append((Double(object.frame.minY), Double(object.frame.minX), label))
            }
        }
        return found.sorted { abs($0.y - $1.y) > 8 ? $0.y < $1.y : $0.x < $1.x }.map(\.text)
    }

    private func snapshot(islandID: String, to url: URL) async -> Bool {
        guard let webView = ScenarioWebViews.view(for: islandID) else {
            Trace.line("scenario: no web view for island \(islandID); no picture")
            return false
        }
        // PNG bytes cross the continuation (NSImage is not Sendable). The page is transparent, so draw on the window background.
        var background = NSColor.windowBackgroundColor
        webView.effectiveAppearance.performAsCurrentDrawingAppearance {
            background = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .windowBackgroundColor
        }
        let backing = background
        let data: Data? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, error in
                if let error { Trace.line("scenario: snapshot failed: \(error.localizedDescription)") }
                guard let image, let source = image.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) }),
                      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: source.pixelsWide,
                                                 pixelsHigh: source.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0) else {
                    continuation.resume(returning: image?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) }?
                        .representation(using: .png, properties: [:]))
                    return
                }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                let rect = NSRect(x: 0, y: 0, width: source.pixelsWide, height: source.pixelsHigh)
                backing.setFill()
                rect.fill()
                source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                continuation.resume(returning: rep.representation(using: .png, properties: [:]))
            }
        }
        guard let png = data else { return false }
        return (try? png.write(to: url)) != nil
    }

    // MARK: - The end

    /// Exit status when the app quits without the runner asking; otherwise such a run exited 0.
    static let quitBeforeEndCode: Int32 = 3

    /// Writes `case.json` with steps so far (missing ones "no_result"). Nil when no case runs or it has ended.
    static func quitBeforeEnd() -> Int32? {
        guard let runner = running, exitCode == nil else { return nil }
        let code = quitBeforeEndCode
        let step = runner.stepMarks.last.map { "during step \($0.number)" } ?? "before the first step"
        let reason = "the app quit before the case ended, \(step)"
        Trace.line("scenario: \(reason)")
        runner.timeouts.append(reason)
        runner.writeJSON(runner.summary(code: code, error: reason),
                         to: runner.configuration.out.appendingPathComponent("case.json"))
        exitCode = code
        return code
    }

    @discardableResult
    private func recordStepsWithNoResult() -> [Int] {
        let recorded = Set(stepRecords.compactMap { $0["step"] as? Int })
        let missing = scenario.steps.filter { !recorded.contains($0.index + 1) }
        for step in missing {
            stepRecords.append(["step": step.index + 1, "verb": step.verb, "result": "no_result",
                                "reason": "the case ended before this step had a result"])
        }
        return missing.map { $0.index + 1 }
    }

    /// Passes only when code is 0 and every planned step has a result other than "no_result".
    private func summary(code: Int32, error: String?) -> [String: Any] {
        let noResult = recordStepsWithNoResult()
        var code = code
        if code == 0, !noResult.isEmpty {
            code = 1
            timeouts.append("steps with no result: \(noResult.map(String.init).joined(separator: ", "))")
        }
        var summary: [String: Any] = [
            "id": scenario.id, "pack": scenario.pack, "input": scenario.input.rawValue,
            "passed": code == 0, "exit_code": Int(code),
            "seconds": round1(Date().timeIntervalSince(started)),
            "steps_run": stepRecords.filter { !["skipped", "no_result"].contains($0["result"] as? String ?? "") }.count,
            "steps_planned": scenario.steps.count,
            "run_id": configuration.runID, "data_folder": configuration.dataFolder.path,
        ]
        if !noResult.isEmpty { summary["steps_no_result"] = noResult }
        if let error { summary["error"] = error }
        if let picked = events.events.last(where: { $0.name == "skill_picked" }) {
            summary["skill"] = picked.fields["skill"] ?? ""
            summary["depth"] = picked.fields["depth"] ?? ""
        }
        if let routed = events.events.last(where: { $0.name == "jev_routed" }) {
            summary["jev_skill"] = routed.fields["skill"] ?? ""
            summary["jev_source"] = routed.fields["source"] ?? ""
        }
        summary["timeouts"] = timeouts
        let slept = sleepMeter.sample()
        if slept >= 1 { summary["mac_slept_s"] = round1(slept) }
        summary["skill_choices"] = events.events.filter { $0.name == "skill_picked" || $0.name == "jev_routed" }
            .map { ["event": $0.name, "t": seconds($0.at), "fields": $0.fields] as [String: Any] }
        summary["steps"] = stepRecords
        return summary
    }

    private func finish(code: Int32, error: String?) async {
        tick()
        let written = summary(code: code, error: error)
        let code = Int32((written["exit_code"] as? Int) ?? Int(code))
        if let noIdleSleep { ProcessInfo.processInfo.endActivity(noIdleSleep) }
        writeJSON(written, to: configuration.out.appendingPathComponent("case.json"))
        // Set before clean-up: a quit during clean-up still exits with this code.
        Self.exitCode = code
        Trace.line("scenario: done case=\(scenario.id) code=\(code)")

        if app.voice.conversation.status == .live { await app.voice.stopConversation() }
        await stopRecording()
        ScenarioAudioDevices.restore()
        events.detach()
        // Dispatched to the main queue: `applicationShouldTerminate` needs the main actor this task holds. The telemetry flush does not answer in scenario runs, so exit after 8 s.
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            FileHandle.standardError.write(Data("scenario: quit did not finish in 8 s; exiting\n".utf8))
            exit(code)
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    // MARK: - The video

    private func startRecording() async {
        guard recording else { return }
        let url = configuration.out.appendingPathComponent("run.mp4")
        if let failure = await recorder.start(to: url) {
            Trace.line("scenario: recording did not start: \(failure)")
            write("recording did not start: \(failure)\n", to: configuration.out.appendingPathComponent("record-error.txt"))
        }
    }

    /// A file not finished in 10 s is left as is (it is written in 2 s fragments).
    private func stopRecording() async {
        writeSubtitles()
        guard recorder.isRecording else { return }
        recordingStopped = false
        Task { @MainActor in
            if let failure = await self.recorder.stop() {
                self.write("recording did not finish: \(failure)\n",
                           to: self.configuration.out.appendingPathComponent("record-error.txt"))
            }
            self.recordingStopped = true
        }
        let deadline = Date().addingTimeInterval(10)
        while !recordingStopped, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let finished = recordingStopped
        if !finished { Trace.line("scenario: recording did not finish in 10 s; run.mp4 left in fragments") }
    }

    private func writeSubtitles() {
        let zero = recorder.firstFrameAt ?? started
        let end = Date()
        func stamp(_ date: Date) -> String {
            let total = max(0, date.timeIntervalSince(zero))
            let millis = Int((total * 1000).rounded())
            return String(format: "%02d:%02d:%02d.%03d", millis / 3_600_000, millis / 60_000 % 60,
                          millis / 1000 % 60, millis % 1000)
        }
        var text = "WEBVTT\n\n"
        for (index, mark) in stepMarks.enumerated() {
            let next = index + 1 < stepMarks.count ? stepMarks[index + 1].at : end
            guard next > zero else { continue }
            text += "\(mark.number)\n\(stamp(mark.at)) --> \(stamp(max(next, mark.at.addingTimeInterval(0.5))))\n"
            text += "Step \(mark.number): \(mark.text)\n\n"
        }
        write(text, to: configuration.out.appendingPathComponent("steps.vtt"))
    }

    private static func subtitle(for step: ScenarioCase.Step) -> String {
        let action: String
        if let say = step.say {
            action = "say \"\(say)\"" + (step.interrupts ? " (interrupts)" : "")
        } else if let paste = step.paste {
            action = "paste \"\(paste.count > 80 ? String(paste.prefix(80)) + "…" : paste)\""
        } else if let file = step.dropFile {
            action = "drop \(file)"
        } else if let click = step.click {
            action = "click \(click)"
        } else if step.endTalk {
            action = "end Talk"
        } else {
            action = "wait"
        }
        guard let wait = step.wait else { return action }
        let what = wait + (step.frame.map { " \($0)" } ?? "")
        return action == "wait" ? "wait for \(what)" : "\(action), wait for \(what)"
    }

    // MARK: - Helpers

    private func until(seconds: TimeInterval, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            events.drain()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return condition()
    }

    private func seconds(_ date: Date) -> Double { round1(date.timeIntervalSince(started)) }
    private func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    private func write(_ text: String, to url: URL) {
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func writeJSON(_ object: Any, to url: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: url)
    }
}

/// Wall-clock time the uptime clock (`DispatchTime`, which stops during sleep) did not see.
struct SleepMeter {
    private var wall = Date()
    private var uptime = DispatchTime.now().uptimeNanoseconds
    private var total: TimeInterval = 0

    mutating func sample() -> TimeInterval {
        let nowWall = Date()
        let nowUptime = DispatchTime.now().uptimeNanoseconds
        let wallDelta = nowWall.timeIntervalSince(wall)
        let upDelta = Double(nowUptime &- uptime) / 1_000_000_000
        wall = nowWall
        uptime = nowUptime
        if wallDelta - upDelta > 0.5 { total += wallDelta - upDelta }
        return total
    }
}
#endif
