import Foundation
import Base

// Walk autoplay: each step is applied, its narration said, and the walk moves on only once it
// played in full. A barge-in pauses at the last step the person heard.

public struct WalkStepPlayback: Sendable {
    public var address: Address
    public var narration: String
    /// False when the board drifted from what the step needs: the walk pauses there and the narration is not said.
    public var apply: @Sendable () async -> Bool
    /// An explained process with code marks this pseudocode line as the step plays.
    public var codeLine: Int?
    /// Beats are applied as each clause's audio starts. Fewer than two plays the step whole.
    public var beats: [Beat]

    public struct Beat: Sendable {
        public var narration: String
        public var ids: [String]
        public var apply: @Sendable () async -> Bool
        public init(narration: String, ids: [String], apply: @escaping @Sendable () async -> Bool) {
            self.narration = narration
            self.ids = ids
            self.apply = apply
        }
    }

    public init(address: Address, narration: String, apply: @escaping @Sendable () async -> Bool,
                codeLine: Int? = nil, beats: [Beat] = []) {
        self.address = address
        self.narration = narration
        self.apply = apply
        self.codeLine = codeLine
        self.beats = beats
    }
}

/// Applies a step's beats in order, at most once, when each clause's audio starts or its wait times out.
actor BeatSequencer {
    private let beats: [WalkStepPlayback.Beat]
    private let trace: @Sendable (String) -> Void
    private let step: Int
    private let total: Int
    private var target = -1
    private var applied = 0
    private var running = false
    private var failed = false
    private var audioStart: [Int: ContinuousClock.Instant] = [:]
    private var how: [Int: String] = [:]
    /// So the whiteboard frames the walk only for a step's own edits.
    private let applying: (@Sendable (Bool) -> Void)?
    /// Leading beats already on the board: a resume says their clauses again but does not reapply their edits.
    private let onBoard: Int

    init(beats: [WalkStepPlayback.Beat], step: Int, onBoard: Int = 0,
         applying: (@Sendable (Bool) -> Void)? = nil,
         trace: @escaping @Sendable (String) -> Void) {
        self.applying = applying
        self.beats = beats
        self.step = step
        self.total = beats.count
        self.onBoard = max(0, onBoard)
        self.trace = trace
    }

    var appliedCount: Int { applied }
    var didFail: Bool { failed }

    func audioStarted(_ index: Int) async {
        if audioStart[index] == nil { audioStart[index] = ContinuousClock.now }
        await reach(index, as: "audio_start")
    }

    func timedOut(_ index: Int) async {
        guard applied <= index else { return }
        trace("walk beat stalled step=\(step + 1) beat=\(index + 1)/\(total) reason=no_audio_after_6s")
        await reach(index, as: "timeout")
    }

    func finish() async { await reach(total - 1, as: "finish") }

    private func reach(_ index: Int, as kind: String) async {
        target = max(target, min(index, total - 1))
        for beat in applied...max(applied, target) where how[beat] == nil { how[beat] = kind }
        guard !running, !failed else { return }
        running = true
        while applied <= target, !failed {
            let beat = applied
            guard beat >= onBoard else {
                trace("walk beat kept step=\(step + 1) beat=\(beat + 1)/\(total) reason=already_on_board")
                applied += 1
                continue
            }
            applying?(true)
            let ok = await beats[beat].apply()
            applying?(false)
            let now = ContinuousClock.now
            let lag = audioStart[beat].map { Int(((now - $0) / .milliseconds(1)).rounded()) }
            trace("walk beat played step=\(step + 1) beat=\(beat + 1)/\(total) ids=\(beats[beat].ids.joined(separator: ","))"
                  + " applied_at=\(how[beat] ?? "audio_start")"
                  + " lag_ms=\(lag.map(String.init) ?? "none") ok=\(ok ? "yes" : "no")")
            if !ok { failed = true }
            applied += 1
        }
        running = false
    }
}

public actor WalkPlayer {

    public enum Outcome: Sendable, Equatable {
        case finished
        case paused(at: Int?)
        case drifted(step: Int)
        /// A stopped loop leaves the walk store to whoever stopped it.
        case stopped
        case noWalk
    }

    public static let speechOwner = "walk"

    private let store: WalkStore
    private let speaker: any Speaker
    private let person: Patch.Actor
    private let kind: SpeechKind
    private let fireCue: (@Sendable (Address) -> Void)?
    private let fireCodeLine: (@Sendable (Int?) -> Void)?
    private let charactersPerSecond: Double?
    /// Holds the whiteboard camera on the whole drawing while a walk plays.
    private let fireWalkCamera: (@Sendable (_ root: Address, _ hold: Bool, _ parts: [String]) -> Void)?
    /// The whiteboard frames the walk for these edits only; a streamed drawing batch only grows the picture.
    private let fireWalkStep: (@Sendable (_ root: Address, _ applying: Bool) -> Void)?
    private let trace: @Sendable (String) -> Void
    private let lineHeard: (@Sendable (String) -> Void)?
    /// Lines already handed to `lineHeard`, so a step said again after a barge-in is not recorded twice.
    private var linesRecorded: [Address: Set<String>] = [:]
    private var playbacks: [Address: [WalkStepPlayback]] = [:]
    /// Walks whose steps still stream in: a continuous play at the last step waits for the next.
    private var growing: Set<Address> = []
    /// Bumped per registration, so an extension of an older registration is refused.
    private var registrations: [Address: Int] = [:]
    private var resets: [Address: @Sendable () async -> Bool] = [:]
    private var intros: [Address: String] = [:]
    /// A resume within two minutes of hearing the start line does not say it again.
    private var introHeardAt: [Address: Date] = [:]

    public func forgetIntro(root: Address) { introHeardAt[root] = nil }
    private var outros: [Address: (text: String, facts: [String], offers: [String])] = [:]
    private var onWalkEnded: (@Sendable (_ root: Address, _ facts: [String], _ offers: [String]) -> Void)?
    private var held = false { didSet { heldNow.set(held) } }
    /// Readable off the actor: the voice keeps a quiet call open longer while a walk is held.
    private let heldNow = HeldFlag()
    nonisolated public var isHeld: Bool { heldNow.value }
    /// A step a cut left part-heard: clauses heard in full and beats applied.
    private var pausedBeats: [Address: (step: Int, heard: Int, applied: Int, total: Int)] = [:]
    /// A one-beat step applied while its narration was cut: a resume says it again without reapplying.
    private var pausedApplied: [Address: Int] = [:]
    /// A loop that finds the generation moved to this value was stopped, not overtaken by a newer play.
    private var stoppedGeneration = -1
    private var beatProgress: (started: Int, total: Int)?
    private var introPlaying = false
    /// A streaming walk gains steps after its camera is held; a new step count holds it again.
    private var cameraHeld: (root: Address, steps: Int)?
    /// Bumped by every `play` and `stop`; a loop whose generation is old ends without touching the store.
    private var generation = 0
    /// Walks with a step applied since their last reset: starting one at step 0 applies the reset first.
    private var dirty: Set<Address> = []
    private var autoplaying: Set<Address> = []
    private var playing: (root: Address, step: Int, heard: Bool)?
    /// Walks speaking under another owner (the guide tour's opening, so its floor rule applies to it alone).
    private var speechOwners: [Address: String] = [:]
    private var playingOwner = WalkPlayer.speechOwner
    private var lastRoot: Address?
    /// A walk this player paused itself; the next turn's plan decides it (noise resumes, else pause or stop).
    private var heldPausedRoot: Address?
    /// So the loop `pause(byTurn:)` ended reports a pause, not a stop.
    private var turnPauseGeneration = -1
    private var onPausedByTurn: (@Sendable (_ root: Address, _ turn: UUID, _ pausedAt: Int?,
                                            _ landed: Bool) -> Void)?
    private var stepObserver: (@Sendable (_ step: Int, _ total: Int, _ narrated: String) -> Void)?
    private let stall: WalkStallWatch

    public func observeSteps(_ observer: (@Sendable (_ step: Int, _ total: Int, _ narrated: String) -> Void)?) {
        stepObserver = observer
    }

    public init(store: WalkStore, speaker: any Speaker, person: Patch.Actor = .localPerson,
                kind: SpeechKind = .announcement(.waitForPause),
                fireCue: (@Sendable (Address) -> Void)? = nil,
                fireCodeLine: (@Sendable (Int?) -> Void)? = nil,
                fireWalkCamera: (@Sendable (_ root: Address, _ hold: Bool, _ parts: [String]) -> Void)? = nil,
                fireWalkStep: (@Sendable (_ root: Address, _ applying: Bool) -> Void)? = nil,
                charactersPerSecond: Double? = BicycleCloudSpeechSession.fallbackCharactersPerSecond,
                lineHeard: (@Sendable (String) -> Void)? = nil,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.trace = trace
        self.lineHeard = lineHeard
        self.stall = WalkStallWatch(trace: trace)
        self.fireWalkCamera = fireWalkCamera
        self.fireWalkStep = fireWalkStep
        self.fireCodeLine = fireCodeLine
        self.store = store
        self.speaker = speaker
        self.person = person
        self.kind = kind
        self.fireCue = fireCue
        self.charactersPerSecond = charactersPerSecond
    }

    /// `reset` puts the drawing back in its start state, applied before step 0 on a start over or replay.
    public func register(root: Address, steps: [WalkStepPlayback],
                         reset: (@Sendable () async -> Bool)? = nil, intro: String? = nil,
                         outro: (text: String, facts: [String], offers: [String])? = nil) {
        // A registration on the playing walk's root is the same drawing by its owner; other drawings register beside it.
        if let now = playing, now.root == root {
            trace("walk registered again root=\(root.traceName) while playing step=\(now.step + 1)")
        }
        playbacks[root] = steps
        lastRoot = root
        if heldPausedRoot == root { heldPausedRoot = nil }
        registrations[root, default: 0] += 1
        growing.remove(root)
        if cameraHeld?.root == root { holdCamera(root, force: true) }
        linesRecorded[root] = nil
        outros[root] = outro.flatMap { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        pausedBeats[root] = nil
        pausedApplied[root] = nil
        resets[root] = reset
        speechOwners[root] = nil
        intros[root] = intro.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    public func registration(root: Address) -> Int { registrations[root] ?? 0 }

    public func markGrowing(root: Address) {
        growing.insert(root)
        trace("walk growing root=\(root.traceName) steps=\(playbacks[root]?.count ?? 0)")
    }

    public func extend(root: Address, registration: Int, steps: [WalkStepPlayback],
                       reset: (@Sendable () async -> Bool)?,
                       outro: (text: String, facts: [String], offers: [String])?, finished: Bool) async {
        guard registrations[root] == registration, let had = playbacks[root] else {
            trace("walk grow refused root=\(root.traceName) reason=registered again")
            return
        }
        if steps.count >= had.count {
            playbacks[root] = steps
            if let reset { resets[root] = reset }
            if steps.count > had.count {
                await store.extendSteps(root: root, steps: steps.map(\.address), for: person)
            }
        }
        if let outro, !outro.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { outros[root] = outro }
        if finished { growing.remove(root) }
        // Held again when the stream finishes: the drawing those steps name may have landed after the last hold.
        if let camera = cameraHeld, camera.root == root {
            holdCamera(root, force: finished)
        }
        trace("walk grew root=\(root.traceName) steps=\(playbacks[root]?.count ?? 0) finished=\(finished ? "yes" : "no")"
              + " outro=\(outros[root] == nil ? "no" : "yes")")
    }

    public func setOnWalkEnded(_ handler: (@Sendable (_ root: Address, _ facts: [String], _ offers: [String]) -> Void)?) {
        onWalkEnded = handler
    }

    public func setOnPausedByTurn(_ handler: (@Sendable (_ root: Address, _ turn: UUID, _ pausedAt: Int?,
                                                         _ landed: Bool) -> Void)?) {
        onPausedByTurn = handler
    }

    public func walkSurface() -> SurfaceID? {
        (playing?.root ?? lastRoot)?.surface
    }

    /// A turn not writing to the walk's surface paused it; the step in hand is said again on resume. Returns whether paused.
    @discardableResult
    public func pause(byTurn turn: UUID) async -> Bool {
        guard let root = playing?.root ?? heldPausedRoot ?? (introPlaying ? lastRoot : nil) else { return false }
        let step = playing.map { String($0.step + 1) } ?? "-"
        heldPausedRoot = nil
        // Set before `stop()`, which bumps the generation before its first await, so the loop it ends reads it.
        turnPauseGeneration = generation + 1
        await stop()
        held = false
        let pausedAt = await store.walk(root: root, for: person)?.pausedAt
        trace("walk paused by turn=\(Self.turnName(turn)) root=\(root.traceName) step=\(step)"
              + " paused_at=\(pausedAt.map { String($0 + 1) } ?? "none")")
        onPausedByTurn?(root, turn, pausedAt, false)
        return true
    }

    /// A walk landed while `turn` held the floor: it waits at step 1, marked paused, so a yes to continue resumes it.
    public func notePausedByTurn(root: Address, turn: UUID) async {
        if let walk = await store.walk(root: root, for: person), walk.state == .playing, walk.cursor == nil {
            await store.pause(atLastFullyPlayed: nil, chunkSteps: [0], root: root, for: person, by: .player)
        }
        trace("walk paused by turn=\(Self.turnName(turn)) root=\(root.traceName) step=- paused_at=none landed=yes")
        onPausedByTurn?(root, turn, nil, true)
    }

    /// A turn started: no further step starts and the walk reads as paused on the step in hand. Nothing is cut.
    public func holdForTurn(_ turn: UUID?) async {
        guard let playing else { return }
        held = true
        await store.pause(atLastFullyPlayed: 0, chunkSteps: [playing.step], root: playing.root, for: person,
                          by: .player)
        trace("walk held at turn start turn=\(turn.map(Self.turnName) ?? "none") step=\(playing.step + 1)"
              + " root=\(playing.root.traceName)")
    }

    /// A noise turn ended the hold: a running loop goes on; a walk this player paused plays on.
    public func releaseHold(reason: String) async {
        if held, let playing {
            held = false
            await store.resume(autoplay: autoplaying.contains(playing.root), root: playing.root, for: person)
            trace("walk hold released reason=\(reason) resumed=in_place")
            return
        }
        held = false
        guard let root = heldPausedRoot else { return }
        heldPausedRoot = nil
        trace("walk hold released reason=\(reason) resumed=from_pause root=\(root.traceName)")
        Task { await self.resume(root: root) }
    }

    public func forgetSelfPause() {
        heldPausedRoot = nil
    }

    static func turnName(_ turn: UUID) -> String {
        String(turn.uuidString.prefix(8)).lowercased()
    }

    /// A barge-in: no further step or beat starts; the step in hand keeps only beats whose audio started.
    public func hold(reason: String) {
        guard let playing else { return }
        held = true
        let beats = beatProgress.map { "beat=\($0.started)/\($0.total) heard_beats=\(max(0, $0.started - 1))" } ?? "beat=none"
        trace("walk held at barge-in step=\(playing.step + 1) \(beats) reason=\(reason)")
    }

    public func speak(as owner: String, root: Address) {
        speechOwners[root] = owner
    }

    /// Held again when the step count changes and at each play's start, so a streaming drawing is framed whole.
    private func holdCamera(_ root: Address, force: Bool = false) {
        guard let fireWalkCamera else { return }
        let steps = playbacks[root] ?? []
        if !force, let camera = cameraHeld, camera.root == root, camera.steps == steps.count { return }
        cameraHeld = (root, steps.count)
        fireWalkCamera(root, true, steps.compactMap(\.address.part))
    }

    private func releaseCamera() {
        guard let fireWalkCamera, let root = cameraHeld?.root else { return }
        cameraHeld = nil
        fireWalkCamera(root, false, [])
    }

    /// Resets the drawing when a step was applied since its last reset, and stops the walk. Returns whether it reset.
    @discardableResult
    public func resetIfPlayed(root: Address) async -> Bool {
        guard dirty.contains(root), let reset = resets[root] else { return false }
        generation += 1
        stall.end()
        releaseCamera()
        playing = nil
        autoplaying.remove(root)
        _ = await reset()
        dirty.remove(root)
        pausedBeats[root] = nil
        pausedApplied[root] = nil
        await store.noteDrawn(nil, root: root, for: person)
        return true
    }

    public func hasPlayback(root: Address) -> Bool {
        playbacks[root] != nil
    }

    /// A result that lands meanwhile and does not own the walk's surface waits instead of taking the player.
    public func isPlaying() -> Bool {
        playing != nil || introPlaying
    }

    public func narrations(root: Address) -> [String] {
        (playbacks[root] ?? []).map { Self.cues(in: $0.narration, surface: root.surface).text }
    }

    public func isAutoplaying(root: Address) -> Bool {
        autoplaying.contains(root)
    }

    /// `resetFirst` nil resets at step 0 only when the walk was played before.
    @discardableResult
    public func play(root: Address, from index: Int, continuous: Bool = true, resetFirst: Bool? = nil,
                     onFirstApplied: (@Sendable (Bool) -> Void)? = nil) async -> Outcome {
        let op = TurnLedger.latest
        ledgerTurn = op
        let started = generation + 1
        TurnLedger.mark(op, "walk", .started, fields: [
            "walk": root.traceName, "from": String(index + 1),
            "steps": String(playbacks[root]?.count ?? 0), "by": "whiteboard",
        ])
        var outcome = await playSteps(root: root, from: index, continuous: continuous, resetFirst: resetFirst,
                                      onFirstApplied: onFirstApplied)
        if outcome == .stopped, turnPauseGeneration == started + 1 {
            outcome = .paused(at: await store.walk(root: root, for: person)?.pausedAt)
        }
        switch outcome {
        case .finished: TurnLedger.mark(op, "walk", .done)
        case let .paused(at): TurnLedger.mark(op, "walk", .cancelled, reason: "paused_at_step_\((at ?? -1) + 1)")
        case let .drifted(step): TurnLedger.mark(op, "walk", .failed, reason: "step_not_applied_step_\(step + 1)")
        case .stopped: TurnLedger.mark(op, "walk", .cancelled, reason: "stopped")
        case .noWalk: TurnLedger.mark(op, "walk", .failed, reason: "no_walk_for_root")
        }
        return outcome
    }

    private var ledgerTurn: UUID?

    private func playSteps(root: Address, from index: Int, continuous: Bool, resetFirst: Bool?,
                           onFirstApplied: (@Sendable (Bool) -> Void)?) async -> Outcome {
        var told = false
        func tell(_ applied: Bool) {
            guard !told else { return }
            told = true
            onFirstApplied?(applied)
        }
        guard var steps = playbacks[root], steps.indices.contains(index),
              await store.walk(root: root, for: person) != nil else {
            tell(false)
            return .noWalk
        }
        generation += 1
        held = false
        heldPausedRoot = nil
        lastRoot = root
        let mine = generation
        let owner = speechOwners[root] ?? Self.speechOwner
        playingOwner = owner
        if continuous { autoplaying.insert(root) } else { autoplaying.remove(root) }
        await store.resume(autoplay: continuous, root: root, for: person)
        if resetFirst ?? (index == 0 && dirty.contains(root)), let reset = resets[root] {
            _ = await reset()
            if index == 0 { linesRecorded[root] = nil }
            dirty.remove(root)
            pausedBeats[root] = nil
            pausedApplied[root] = nil
            await store.noteDrawn(nil, root: root, for: person)
        }
        // A part-played step's edits count as on the board only for a resume at that step.
        if pausedApplied[root] != index { pausedApplied[root] = nil }
        if let part = pausedBeats[root], part.step != index { pausedBeats[root] = nil }
        // A walk starting while another holds the camera releases that camera first.
        if let held = cameraHeld?.root, held != root { releaseCamera() }
        holdCamera(root, force: true)
        defer { if mine == generation { releaseCamera(); stall.end() } }
        let walkName = root.traceName
        let stall = stall
        // The start state is shown and explained before step 0's ops are applied.
        let introRecentlyHeard = introHeardAt[root].map { Date().timeIntervalSince($0) < 120 } ?? false
        if index == 0, introRecentlyHeard {
            trace("walk start line skipped walk=\(walkName) reason=heard whole before the pause")
        }
        if index == 0, let intro = intros[root], !introRecentlyHeard {
            let (text, cues) = Self.cues(in: intro, surface: root.surface)
            if !text.isEmpty {
                introPlaying = true
                let expected = speakingSeconds(text)
                stall.advance(walk: walkName, step: -1, total: steps.count, phase: "start_line_waiting")
                let clock = CueClock(cues: cues, rate: charactersPerSecond, fire: fireCue)
                let total = steps.count
                let heard = await speaker.say(Utterance(text, owner: owner), as: kind,
                                              onPartStarted: { index in
                                                  if index == 0 {
                                                      clock.start()
                                                      stall.advance(walk: walkName, step: -1, total: total,
                                                                    phase: "start_line_playing", expected: expected)
                                                  }
                                              },
                                              proceed: { [weak self] in await self?.isCurrent(mine) ?? false })
                introPlaying = false
                if heard.wasCut || mine != generation { clock.cancel() }
                trace("walk start line played heard=\(mine != generation ? "stopped" : heard.wasCut ? "cut" : "full") "
                      + "cues=\(cues.count) chars=\(text.count)")
                guard mine == generation else { tell(false); return .stopped }
                if !heard.wasCut {
                    introHeardAt[root] = Date()
                    recordHeard(text, key: "intro", root: root, owner: owner)
                }
                if heard.wasCut {
                    tell(false)
                    autoplaying.remove(root)
                    await store.pause(atLastFullyPlayed: nil, chunkSteps: [0], root: root, for: person, by: .player)
                    heldPausedRoot = root
                    return .paused(at: await store.walk(root: root, for: person)?.pausedAt)
                }
            }
        }
        // The judge reads this line: the first frame is due within 20 s of the turn that asked for it.
        if index == 0 {
            trace("walk start ms_from_turn_end=\(TurnEndClock.msSinceTurnEnd().map(String.init) ?? "none") "
                  + "walk=\(walkName) steps=\(steps.count)")
        }
        var step = index
        var waitingSince: Date?
        while true {
            guard mine == generation else { tell(false); return .stopped }
            if let fresh = playbacks[root], fresh.count >= steps.count { steps = fresh }
            if continuous, step >= steps.count, growing.contains(root), !held {
                if waitingSince == nil {
                    waitingSince = Date()
                    trace("walk waits for step=\(step + 1) reason=example still streaming walk=\(walkName)")
                }
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            if let since = waitingSince {
                trace("walk waited for step=\(step + 1) ms=\(Int(Date().timeIntervalSince(since) * 1000))"
                      + " have=\(steps.count)")
                waitingSince = nil
            }
            guard step <= (continuous ? steps.count - 1 : index) else { break }
            if held {
                held = false
                playing = nil
                autoplaying.remove(root)
                await store.pause(atLastFullyPlayed: nil, chunkSteps: [step], root: root, for: person, by: .player)
                heldPausedRoot = root
                trace("walk paused before step=\(step + 1) reason=held at barge-in")
                return .paused(at: await store.walk(root: root, for: person)?.pausedAt)
            }
            await store.goto(step, root: root, for: person, by: .player)
            dirty.insert(root)
            playing = (root, step, false)
            if steps[step].beats.count >= 2 {
                if step == index { tell(true) }
                if let fireCodeLine, steps.contains(where: { $0.codeLine != nil }) { fireCodeLine(steps[step].codeLine) }
                switch await playBeats(steps[step], step: step, of: steps.count, root: root, owner: owner,
                                       generation: mine, walkName: walkName) {
                case .heard:
                    playing?.heard = true
                    step += 1
                    continue
                case .stopped:
                    return .stopped
                case .drifted:
                    playing = nil
                    await speaker.cancelSpeech(owner: owner)
                    await store.pause(atLastFullyPlayed: nil, chunkSteps: [step], root: root, for: person, by: .player)
                    trace("walk stopped board=\(root.surface) reason=beat_not_applied step=\(step + 1) of=\(steps.count)")
                    return .drifted(step: step)
                case let .cut(heard):
                    playing = nil
                    autoplaying.remove(root)
                    held = false
                    if let part = pausedBeats[root], part.step == step, part.heard < part.total {
                        await store.pause(atLastFullyPlayed: nil, chunkSteps: [step], root: root, for: person,
                                          by: .player)
                    } else {
                        await store.pause(atLastFullyPlayed: heard.lastFullyPlayed,
                                          chunkSteps: Array(repeating: step, count: max(1, heard.chunks.count)),
                                          root: root, for: person, by: .player)
                    }
                    heldPausedRoot = root
                    return .paused(at: await store.walk(root: root, for: person)?.pausedAt)
                }
            }
            stall.advance(walk: walkName, step: step, total: steps.count, phase: "applying")
            let applied: Bool
            if pausedApplied[root] == step {
                pausedApplied[root] = nil
                trace("walk step kept n=\(step + 1) reason=already_on_board")
                applied = true
            } else {
                fireWalkStep?(root, true)
                applied = await steps[step].apply()
                fireWalkStep?(root, false)
            }
            // A stop at the last step leaves the walk finished, not paused.
            if applied { await store.noteDrawn(step, root: root, for: person) }
            if step == index { tell(applied) }
            // A stop while the step was applied: its narration is not said.
            guard mine == generation else {
                if applied, generation == stoppedGeneration { pausedApplied[root] = step }
                played(step, of: steps.count, applied: applied, narrated: "stopped")
                return .stopped
            }
            guard applied else {
                played(step, of: steps.count, applied: false, narrated: "no")
                playing = nil
                await store.pause(atLastFullyPlayed: nil, chunkSteps: [step], root: root, for: person, by: .player)
                trace("walk stopped board=\(root.surface) reason=step_not_applied step=\(step + 1) of=\(steps.count)")
                return .drifted(step: step)
            }
            if let fireCodeLine, steps.contains(where: { $0.codeLine != nil }) { fireCodeLine(steps[step].codeLine) }
            let (text, cues) = Self.cues(in: steps[step].narration, surface: root.surface)
            guard !text.isEmpty else {
                played(step, of: steps.count, applied: true, narrated: "empty")
                playing?.heard = true
                step += 1
                continue
            }
            // The cue clock starts at the narration's first played sample.
            let expected = speakingSeconds(text)
            stall.advance(walk: walkName, step: step, total: steps.count, phase: "narration_waiting")
            let clock = CueClock(cues: cues, rate: charactersPerSecond, fire: fireCue)
            let (stepNow, total) = (step, steps.count)
            let heard = await speaker.say(Utterance(text, owner: owner), as: kind,
                                          onPartStarted: { index in
                                              if index == 0 {
                                                  clock.start()
                                                  stall.advance(walk: walkName, step: stepNow, total: total,
                                                                phase: "narration_playing", expected: expected)
                                              }
                                          },
                                          proceed: { [weak self] in await self?.isCurrent(mine) ?? false })
            // A cut drops the cues of its unheard words.
            if heard.wasCut || mine != generation { clock.cancel() }
            // The step is on the board but its line was not heard in full: a resume says it again without reapplying.
            if mine == generation ? heard.wasCut : generation == stoppedGeneration { pausedApplied[root] = step }
            played(step, of: steps.count, applied: true, narrated: mine != generation ? "stopped" : heard.wasCut ? "cut" : "full",
                   cues: cues.count)
            guard mine == generation else { return .stopped }
            if !heard.wasCut { recordHeard(text, key: "step-\(step + 1)", root: root, owner: owner) }
            if heard.wasCut {
                playing = nil
                autoplaying.remove(root)
                await store.pause(atLastFullyPlayed: heard.lastFullyPlayed,
                                  chunkSteps: Array(repeating: step, count: max(1, heard.chunks.count)),
                                  root: root, for: person, by: .player)
                heldPausedRoot = root
                return .paused(at: await store.walk(root: root, for: person)?.pausedAt)
            }
            playing?.heard = true
            step += 1
        }
        playing = nil
        if continuous || index == steps.count - 1 {
            trace("walk ended island=\(root.surface) root=\(root.traceName) steps=\(steps.count) by=whiteboard")
            if mine == generation { await store.end(root: root, for: person, reason: "played to the end") }
            if let outro = outros[root], mine == generation, !held {
                let (text, cues) = Self.cues(in: outro.text, surface: root.surface)
                let clock = CueClock(cues: cues, rate: charactersPerSecond, fire: fireCue)
                let heard = await speaker.say(Utterance(text, owner: owner), as: kind,
                                              onPartStarted: { index in if index == 0 { clock.start() } },
                                              proceed: { [weak self] in await self?.isCurrent(mine) ?? false })
                if heard.wasCut || mine != generation { clock.cancel() }
                if !heard.wasCut, mine == generation { recordHeard(text, key: "outro", root: root, owner: owner) }
                trace("walk outro said reason=\(outro.facts.contains("reason") ? "yes" : "no")"
                      + " takeaway=\(outro.facts.contains("takeaway") ? "yes" : "no")"
                      + " offers=\(outro.offers.map { $0.split(separator: "|").first.map(String.init) ?? $0 }.joined(separator: ","))"
                      + " heard=\(mine != generation ? "stopped" : heard.wasCut ? "cut" : "full")"
                      + " by=whiteboard")
                if !heard.wasCut, let key = outro.facts.first(where: { $0.hasPrefix("key=") }) {
                    ExampleSpentLedger.shared.mark(outro.facts.filter { !$0.hasPrefix("key=") },
                                                   key: String(key.dropFirst(4)))
                }
                if mine == generation, !outro.offers.isEmpty {
                    // `offers`: `id|words`, or a bare id. Jev's `offer_choice` picks one; no words are read.
                    let options = outro.offers.map { raw -> JevAnswers.Option in
                        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
                        return JevAnswers.Option(key: parts[0], label: parts.count > 1 ? parts[1] : parts[0])
                    }
                    TurnRecords.holdOffer(Decide.Offer(asked: outro.text, kind: .waysDeeper(
                        island: root.surface, options: options, pr: nil)))
                    trace("walk outro offer held surface=\(root.surface) options=\(outro.offers.count)")
                }
                onWalkEnded?(root, outro.facts.filter { !$0.hasPrefix("key=") }, outro.offers)
            }
        }
        return .finished
    }

    private enum BeatsOutcome { case heard, stopped, drifted, cut(Heard) }

    /// Says a step's beats as one utterance, applying each when its audio starts, or 6 s after it
    /// was due. A cut applies the rest, so the step stands whole where the walk pauses.
    private func playBeats(_ playback: WalkStepPlayback, step: Int, of total: Int, root: Address, owner: String,
                           generation mine: Int, walkName: String) async -> BeatsOutcome {
        // Resume from the first clause not heard in full; apply only beats not on the board yet.
        var skip = 0
        var onBoard = 0
        if let part = pausedBeats[root], part.step == step, part.heard < playback.beats.count {
            skip = part.heard
            onBoard = max(0, part.applied - part.heard)
            trace("walk resume from step=\(step + 1) beat=\(skip + 1)/\(playback.beats.count)"
                  + " applied_beats=\(part.applied) reason=answered")
        }
        pausedBeats[root] = nil
        let skipped = skip
        let beats = Array(playback.beats.dropFirst(skip))
        beatProgress = (skip, playback.beats.count)
        let parsed = beats.map { Self.cues(in: $0.narration, surface: root.surface) }
        var beatSignal: (@Sendable (Bool) -> Void)?
        if let fire = fireWalkStep { beatSignal = { @Sendable (on: Bool) in fire(root, on) } }
        let sequencer = BeatSequencer(beats: beats, step: step, onBoard: onBoard, applying: beatSignal,
                                      trace: trace)
        let clocks = parsed.map { CueClock(cues: $0.cues, rate: charactersPerSecond, fire: fireCue) }
        let seconds = parsed.map { speakingSeconds($0.text) }
        let stall = stall
        let timers = TimerBag()
        @Sendable func arm(_ beat: Int, after delay: Double) {
            guard beat < beats.count else { return }
            timers.add(Task {
                try? await sleepWithoutStalling(for: .milliseconds(Int(delay * 1000)))
                guard !Task.isCancelled else { return }
                stall.advance(walk: walkName, step: step, total: total, phase: "beat_\(beat + 1)_timeout")
                await sequencer.timedOut(beat)
                arm(beat + 1, after: seconds[beat] + WalkPlayer.beatPatience)
            })
        }
        stall.advance(walk: walkName, step: step, total: total, phase: "narration_waiting")
        let parts = parsed.enumerated().map { index, part in
            SpeechChunk(text: part.text, isMidSentence: index < parsed.count - 1
                            && !(part.text.last.map { ".!?".contains($0) } ?? false))
        }
        let expected = seconds.reduce(0, +)
        let heard = await speaker.say(Utterance(parts: parts, owner: owner), as: kind,
                                      onPartStarted: { index in
                                          timers.cancelAll()
                                          guard index < beats.count else { return }
                                          clocks[index].start()
                                          if index == 0 {
                                              stall.advance(walk: walkName, step: step, total: total,
                                                            phase: "narration_playing", expected: expected)
                                          }
                                          Task { await sequencer.audioStarted(index) }
                                          Task { await self.noteBeatStarted(skipped + index + 1) }
                                          arm(index + 1, after: seconds[index] + WalkPlayer.beatPatience)
                                      },
                                      proceed: { [weak self] in
                                          let current = await self?.isCurrent(mine) ?? false
                                          if current { arm(0, after: WalkPlayer.beatPatience) }
                                          return current
                                      })
        timers.cancelAll()
        if heard.wasCut || mine != generation { clocks.forEach { $0.cancel() } }
        // A cut never applies an unheard beat.
        if !heard.wasCut, mine == generation { await sequencer.finish() }
        let applied = await sequencer.appliedCount
        if skip + applied >= playback.beats.count { await store.noteDrawn(step, root: root, for: person) }
        beatProgress = nil
        if heard.wasCut || mine != generation, skip + applied > 0 {
            // Heard is the unbroken run of clauses played in full; an edit can be on the board for a clause cut part-way.
            let heardBeats = skip + (heard.lastFullyPlayed.map { $0 + 1 } ?? 0)
            // Beats kept from an earlier cut stay on the board even when not reached.
            let onBoardBeats = skip + max(applied, onBoard)
            pausedBeats[root] = (step, min(heardBeats, onBoardBeats), onBoardBeats, playback.beats.count)
            trace("walk beats at cut step=\(step + 1) heard_beats=\(min(heardBeats, onBoardBeats))"
                  + " applied_beats=\(onBoardBeats)/\(playback.beats.count)")
        }
        let narrated = mine != generation ? "stopped" : heard.wasCut ? "cut" : "full"
        played(step, of: total, applied: !(await sequencer.didFail), narrated: narrated,
               cues: parsed.reduce(0) { $0 + $1.cues.count })
        guard mine == generation else { return .stopped }
        if await sequencer.didFail { return .drifted }
        if !heard.wasCut {
            let whole = playback.beats.map { Self.cues(in: $0.narration, surface: root.surface).text }
                .joined(separator: " ")
            recordHeard(whole, key: "step-\(step + 1)", root: root, owner: owner)
        }
        if heard.wasCut { return .cut(heard) }
        return .heard
    }

    static let beatPatience: Double = 6

    /// Only the walk's own owner records: a walk the guide tour speaks is left alone.
    private func recordHeard(_ text: String, key: String, root: Address, owner: String) {
        guard let lineHeard, owner == Self.speechOwner else { return }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        if linesRecorded[root]?.contains(key) == true {
            trace("walk line not written to chat walk=\(root.traceName) line=\(key) reason=already written")
            return
        }
        linesRecorded[root, default: []].insert(key)
        lineHeard(line)
        trace("walk line written to chat walk=\(root.traceName) line=\(key) chars=\(line.count)")
    }

    @discardableResult
    public func resume(root: Address) async -> Outcome {
        guard let walk = await store.walk(root: root, for: person) else { return .noWalk }
        return await play(root: root, from: (walk.pausedAt ?? walk.cursor ?? -1) + 1)
    }

    public func rewind(root: Address) async {
        await stop()
        _ = await resetIfPlayed(root: root)
        if let walk = await store.walk(root: root, for: person) {
            await store.push(Walk(root: root, steps: walk.steps, label: walk.label, way: walk.way), for: person)
        }
    }

    @discardableResult
    public func playNext(root: Address, continuous: Bool) async -> Outcome {
        await stop()
        guard let walk = await store.walk(root: root, for: person) else { return .noWalk }
        let next = (walk.pausedAt ?? walk.cursor ?? -1) + 1
        return await play(root: root, from: next < walk.steps.count ? next : 0,
                          continuous: continuous, resetFirst: next >= walk.steps.count)
    }

    /// Ends the playing walk, paused at the step in hand if heard in full, else before it. Called when a plan takes the picture.
    public func stop() async {
        generation += 1
        stoppedGeneration = generation
        heldPausedRoot = nil
        stall.end()
        autoplaying.removeAll()
        releaseCamera()
        // A narration already handed over is cut, so it cannot play after the person's new turn.
        if playing != nil || introPlaying {
            introPlaying = false
            await speaker.cancelSpeech(owner: playingOwner)
        }
        guard let playing else { return }
        self.playing = nil
        await store.pause(atLastFullyPlayed: playing.heard ? 0 : nil, chunkSteps: [playing.step],
                          root: playing.root, for: person, by: .player)
    }

    // MARK: - Cues

    public static func cues(in narration: String, surface: SurfaceID) -> (text: String, cues: [Cue]) {
        var parser = CueParser()
        var text = ""
        var cues: [Cue] = []
        // A marker split before its key leaves the key as words; the key after an empty marker is a cue, never said.
        var keyFollows = false
        for piece in parser.feed(narration) + parser.finish() {
            switch piece {
            case var .text(value):
                if keyFollows {
                    keyFollows = false
                    let key = value.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
                    if !key.isEmpty, CueMarkers.isKey(String(key)) {
                        cues.append(Cue(offset: text.count, address: Address(surface: surface, part: String(key))))
                        value = String(value.dropFirst(key.count))
                        if text.last?.isWhitespace ?? true { value = String(value.drop { $0 == " " }) }
                    }
                }
                text += value
            case let .malformed(span) where span.hasSuffix("hl:") || span.hasSuffix("hl: "):
                keyFollows = true
            case let .marker(.show(key, _)): cues.append(Cue(offset: text.count, address: Address(surface: surface, part: key)))
            case let .marker(.point(key)) where ControlPointer.isControl(key):
                cues.append(Cue(offset: text.count, address: ControlPointer.address(key)))
            case .marker, .malformed: break
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lead = text.prefix { $0.isWhitespace }.count
        return (trimmed, cues.map { Cue(offset: max(0, $0.offset - lead), address: $0.address, walk: true) })
    }

    private func isCurrent(_ generation: Int) -> Bool { generation == self.generation && !held }

    private func noteBeatStarted(_ number: Int) {
        if let progress = beatProgress { beatProgress = (max(progress.started, number), progress.total) }
    }

    /// 15 characters a second when no rate is set.
    private func speakingSeconds(_ text: String) -> TimeInterval {
        Double(text.count) / max(1, charactersPerSecond ?? 15)
    }

    private func played(_ step: Int, of total: Int, applied: Bool, narrated: String, cues: Int = 0) {
        trace("walk step played n=\(step + 1) applied=\(applied) narrated=\(narrated) cues=\(cues)")
        TraceEvents.decision("walk_frame_played", ["n": .int(step + 1), "of": .int(total), "applied": .bool(applied),
                                                   "by": .string("whiteboard")])
        if applied { TurnLedger.mark(ledgerTurn, "walk", .firstOutput) }
        TurnLedger.note(ledgerTurn, "walk", event: applied ? "step_applied" : "step_not_applied",
                        fields: ["step": String(step + 1), "of": String(total), "narrated": narrated])
        stepObserver?(step, total, narrated)
    }
}

final class TimerBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    func add(_ task: Task<Void, Never>) { lock.withLock { tasks.append(task) } }
    func cancelAll() { lock.withLock { tasks.forEach { $0.cancel() }; tasks = [] } }
}

/// Fires each cue at its offset at the speaking rate, from the narration's first played sample.
public final class CueClock: @unchecked Sendable {
    private let cues: [Cue]
    private let rate: Double?
    private let fire: (@Sendable (Address) -> Void)?
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var cancelled = false

    public init(cues: [Cue], rate: Double?, fire: (@Sendable (Address) -> Void)?) {
        self.cues = cues
        self.rate = rate
        self.fire = fire
    }

    public func start() {
        guard let fire, !cues.isEmpty else { return }
        let started = cues.map { cue in
            let delay = rate.map { Double(cue.offset) / $0 } ?? 0
            return Task {
                if delay > 0 { try? await sleepWithoutStalling(for: .milliseconds(Int((delay * 1000).rounded()))) }
                guard !Task.isCancelled else { return }
                fire(cue.address)
            }
        }
        lock.withLock {
            if cancelled { started.forEach { $0.cancel() } } else { tasks += started }
        }
    }

    public func cancel() {
        lock.withLock {
            cancelled = true
            tasks.forEach { $0.cancel() }
            tasks = []
        }
    }
}

extension WalkPlayer {
    public func adopt(_ walk: Walk, steps: [WalkStepPlayback], reset: @escaping @Sendable () async -> Bool,
                       autoplay: Bool, startOver: Bool, intro: String? = nil,
                       outro: (text: String, facts: [String], offers: [String])? = nil) async {
        // A non-autoplay walk landing while another plays goes under the playing walk, not as the board's latest.
        let otherPlaying = playing.map { $0.root != walk.root } ?? (introPlaying && lastRoot != walk.root)
        let playingRoot = playing?.root ?? (introPlaying ? lastRoot : nil)
        register(root: walk.root, steps: steps, reset: reset, intro: intro, outro: outro)
        introHeardAt[walk.root] = nil
        let stored = Walk(root: walk.root, steps: walk.steps, label: walk.label, autoplay: autoplay, way: walk.way)
        if !autoplay, otherPlaying {
            lastRoot = playingRoot ?? lastRoot
            await store.tuck(stored, for: person)
            trace("walk landed under the playing walk root=\(walk.root.traceName)"
                  + " playing=\(playingRoot?.traceName ?? "none") reason=it never played")
            return
        }
        await store.push(stored, for: person)
        guard autoplay else { return }
        Task { await self.play(root: walk.root, from: 0, continuous: true, resetFirst: startOver) }
    }
}

final class HeldFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
}
