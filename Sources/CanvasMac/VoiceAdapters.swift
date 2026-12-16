import AVFoundation
import AssemblyCore
import Base
import Runtime
import KnowledgeBase
import Perceive
import Decide
import Compose
import Stage
import Work
import EchoKit
import IsolationKit
import FluidAudio
import Foundation

// The real-world implementations of the `CanvasCore` voice seams; they need AVFoundation, FluidAudio, URLSession or sockets.

// MARK: - Microphone

/// 16 kHz because Parakeet expects it; wrong-rate audio does not fail, it transcribes badly.
final class MicrophoneCapture: AudioCapturing, @unchecked Sendable {

    enum CaptureError: LocalizedError {
        case noInputDevice
        case permissionDenied
        case converterUnavailable(String)
        case engineFailed(String)
        case inputChangedMidCapture
        /// The two capture modes share the input node's one tap slot.
        case alreadyCapturing
        /// Fatal on the continuous path: an open mic without AEC transcribes the agent's own voice.
        case echoCancellationUnavailable(String)
        /// The call was failed while the start waited; nothing is reported.
        case startAbandoned

        var errorDescription: String? {
            switch self {
            case .noInputDevice:
                return "No microphone is available."
            case .permissionDenied:
                return "Bicycle is not allowed to use the microphone. "
                    + "Grant it in System Settings › Privacy & Security › Microphone."
            case let .converterUnavailable(detail):
                return "Could not prepare audio conversion: \(detail)"
            case let .engineFailed(detail):
                return "The microphone could not be started: \(detail)"
            case .inputChangedMidCapture:
                return "The audio input changed while you were speaking — try that again."
            case .alreadyCapturing:
                return "The microphone is already in use by another capture mode."
            case let .echoCancellationUnavailable(detail):
                return "Could not enable echo cancellation for hands-free conversation: \(detail)"
            case .startAbandoned:
                return "The microphone start was abandoned because its call ended."
            }
        }
    }

    /// Without this, `AVAudioEngine.start()` fails with a terse non-permission error on a fresh install.
    static func ensurePermission() async throws {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        recordingLog("microphone authorization status=\(authorizationDescription(status))")
        switch status {
        case .authorized:
            recordingLog("microphone authorization already granted")
            return
        case .notDetermined:
            recordingLog("requesting microphone authorization")
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                recordingLog("microphone authorization request denied")
                throw CaptureError.permissionDenied
            }
            recordingLog("microphone authorization request granted")
        case .denied, .restricted:
            recordingLog("microphone authorization unavailable status=\(authorizationDescription(status))")
            throw CaptureError.permissionDenied
        @unknown default:
            recordingLog("microphone authorization returned an unknown status")
            throw CaptureError.permissionDenied
        }
    }

    private static func authorizationDescription(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .notDetermined: "notDetermined"
        case .denied: "denied"
        case .restricted: "restricted"
        @unknown default: "unknown"
        }
    }

    /// Never writes microphone content.
    private static func recordingLog(_ message: String) {
        FileHandle.standardError.write(Data("[canvas recording] \(message)\n".utf8))
    }

    static let targetSampleRate: Double = 16_000

    /// Replaced, not reused, when the voice-processing mode changes: turning it off on the same engine makes the next start fail
    /// with -10868. Shared with the reply players so Apple's canceller sees the reply. Replaced only while no capture runs.
    private let sharedEngine: SharedAudioEngine
    private var engineVoiceProcessing: Bool?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var running = false
    private var formatChanged = false
    private var observer: NSObjectProtocol?

    init(sharedEngine: SharedAudioEngine = SharedAudioEngine()) {
        self.sharedEngine = sharedEngine
    }

    // MARK: - Continuous mode state (Task C1a)
    // Kept apart from push-to-talk state so neither path reasons about the other's leftovers.
    private var continuousRunning = false
    private var continuousOnChunk: (@Sendable (CapturedAudio) -> Void)?
    /// Fires after continuous capture died and was torn down; the caller only reacts.
    private var continuousOnFatalError: (@Sendable (String) -> Void)?
    private var continuousAccumulator: [Float] = []
    /// While a reply plays, LocalVQE waits for the real far end instead of zero padding; with none playing, zeros are correct.
    private var continuousReferencePending: [CapturedAudio] = []
    private var echoStatsHops = 0
    private var echoStatsReferenceHops = 0
    private var echoStatsForcedChunks = 0
    private var echoStatsWindowStart: UInt64 = 0
    /// ERLE is 10·log10(mic / out) over chunks with a non-silent reference.
    private var echoStatsMicEnergy = 0.0
    private var echoStatsOutEnergy = 0.0
    private var echoStatsEchoChunks = 0
    /// −60 dBFS.
    private static let erleReferenceFloor: Double = 1e-6
    private static let echoStatsIntervalSeconds: Double = 10
    private var continuousObserver: SharedAudioEngine.ObservationToken?
    /// Serial keeps chunks in order; user-interactive puts LocalVQE's ggml threads on performance cores.
    private let echoQueue = DispatchQueue(label: "canvas.microphone.echo", qos: .userInteractive)
    /// Checked and set atomically under `lock` at both call sites: configuration changes post on any thread, and two concurrent
    /// rebuilds can double-install the tap on bus 0 (an uncatchable crash).
    private var continuousEstablishing = false
    /// A start whose number is no longer current was abandoned and sets nothing up.
    private var continuousGeneration = 0
    /// Signal-only: no audio samples or transcript text.
    private var continuousChunkCount = 0
    private var continuousSampleCount = 0
    private var continuousPeak: Float = 0
    private var firstContinuousChunkLogged = false
    private var formatMismatchLogged = false
    private var conversionFailureLogged = false

    // MARK: - Microphone liveness
    // Restart the engine when no buffer arrives within 3 s of a start, or after 5 s of exact zeros; at most once per 30 s, logged.
    private var liveBufferTotal = 0
    private var lastAudibleNanos: UInt64 = 0
    private var lastLivenessRestartNanos: UInt64 = 0
    private var livenessSkipLogged = false
    private var silenceWatch: DispatchSourceTimer?
    /// Silence counts only from the later of this and the last audible sample.
    private var lastOutputPlayingNanos: UInt64 = 0
    private var deferredNoBuffersBaseline: Int?
    private var deferralLogged: String?
    private static let silenceRestartSeconds: Double = 5
    private static let livenessRestartSpacingSeconds: Double = 30
    private let livenessQueue = DispatchQueue(label: "canvas.microphone.liveness", qos: .utility)

    // MARK: - Buffer trace (geui#215, CANVAS_TRACE=1 only)
    // Levels only, no audio. Off unless CANVAS_TRACE=1.
    private static let bufferTraceEnabled = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
    private static let bufferTraceInterval: Double = 2
    private var bufferTraceCount = 0
    private var bufferTraceTotal = 0
    private var bufferTraceFrames = 0
    private var bufferTraceChannelSquares: [Double] = []
    private var bufferTraceConvertedSquares: Double = 0
    private var bufferTraceConvertedFrames = 0
    private var bufferTraceWindowStart: UInt64 = 0

    // MARK: - Echo cancellation
    // Read once per conversation, but held under `lock`: the configuration-change observer re-reads it.

    /// `nil` for `.apple` and for push-to-talk, which cannot echo.
    private var echoCanceller: (any EchoCancelling)?
    private var echoReference: EchoReferenceBus?
    /// The two cancellers cannot both run: Apple's gates the near end before ours sees it.
    private var usesAppleVoiceProcessing = true

    var echoDiagnostics: String {
        lock.withLock {
            "apple_voice_processing=\(usesAppleVoiceProcessing ? "on" : "off")"
                + " own_canceller=\(echoCanceller != nil ? "on" : "off")"
        }
    }

    /// Call before `startContinuousCapture`.
    private func currentEngine() -> AVAudioEngine {
        sharedEngine.engine
    }

    /// Call only while no capture is running and no observer is registered against the old engine.
    private func engineForVoiceProcessing(_ wantsApple: Bool) -> AVAudioEngine {
        lock.lock()
        let previous = engineVoiceProcessing
        let rebuild = previous != nil && previous != wantsApple
        if rebuild { engineVoiceProcessing = nil }
        lock.unlock()
        let old = sharedEngine.engine
        let current = rebuild ? sharedEngine.replace() : old
        if rebuild {
            old.inputNode.removeTap(onBus: 0)
            Self.recordingLog("microphone engine rebuilt: voice processing was "
                              + "\(previous == true ? "on" : "off"), now \(wantsApple ? "on" : "off")")
        }
        return current
    }

    private struct EnginePathAction {
        let wasRunning: Bool
        let attachedPlayers: Int
        let mode: String
        let action: String
    }

    /// Reads only this object's state under `lock`, never the engine's, so the main actor never waits for the engine lock.
    var nextCaptureReplacesRunningEngine: Bool {
        lock.lock(); defer { lock.unlock() }
        return engineVoiceProcessing != usesAppleVoiceProcessing
    }

    /// Call only while no capture is running, before the capture observer is registered.
    private func prepareEngineForCapture(wantsApple: Bool) -> EnginePathAction {
        let engine = currentEngine()
        let running = engine.isRunning
        let players = engine.attachedNodes.filter { $0 is AVAudioPlayerNode }.count
        lock.lock()
        let configured = engineVoiceProcessing
        let mismatch = running && configured != wantsApple
        if mismatch { engineVoiceProcessing = nil }
        lock.unlock()
        let mode = configured.map { $0 ? "apple" : "off" } ?? "unset"
        guard mismatch else {
            PlaybackDiag.log("capture prepare-engine action=none wants_apple=\(wantsApple) mode=\(mode) "
                + "players=\(players) \(diagEngineState(engine, inputVP: configured))")
            return EnginePathAction(wasRunning: running, attachedPlayers: players, mode: mode, action: "none")
        }
        engine.inputNode.removeTap(onBus: 0)
        PlaybackDiag.log("capture prepare-engine action=replacing wants_apple=\(wantsApple) mode=\(mode) "
            + "players=\(players) old \(diagEngineState(engine, inputVP: configured))")
        CaptureStartStage.set("engine_replace")
        let replacement = sharedEngine.replace()
        PlaybackDiag.log("capture prepare-engine action=replaced old=\(PlaybackDiag.id(engine)) "
            + "new=\(PlaybackDiag.id(replacement)) new_running=\(replacement.isRunning)")
        return EnginePathAction(wasRunning: running, attachedPlayers: players, mode: mode, action: "replaced")
    }

    /// Only if it is still the one installed, so a tidying caller cannot take away a conversation's.
    @discardableResult
    func removeEchoCanceller(ifIs canceller: AnyObject) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = echoCanceller, (current as AnyObject) === canceller else { return false }
        echoCanceller = nil
        echoReference = nil
        usesAppleVoiceProcessing = true
        return true
    }

    func useEchoCanceller(_ canceller: (any EchoCancelling)?, reference: EchoReferenceBus?) {
        lock.lock()
        echoCanceller = canceller
        echoReference = reference
        usesAppleVoiceProcessing = (canceller == nil)
        lock.unlock()
    }

    // MARK: - Voice isolation (VoxLock)
    private var isolator: VoxLockIsolator?
    private var voiceSampleTap: (@Sendable ([Float]) -> Void)?
    /// Touched only on `echoQueue`.
    private var echoReadyAt: [UInt64] = []
    private var isolationDelayMs: [Double] = []
    /// Touched only on `echoQueue`.
    private var echoArrivedAt: [UInt64] = []

    // MARK: Lag guard
    // VoxLock can run slower than real time; drop stale chunks while lagging, bypass VoxLock for
    // the call when the lag persists or recurs. Touched only on `echoQueue`.
    private var guardStage = 0
    private var guardOverLimit = false
    private var guardEpisodes = 0
    private var guardUnderSince: UInt64 = 0
    private var guardDropChunks = 0
    private var guardDropSamples = 0
    private var guardVoxMs = 0.0
    private var guardVoxChunks = 0
    private static let guardLagSeconds = 1.0
    private static let guardBypassLagSeconds = 2.0
    private static let guardMaxEpisodes = 3
    private static let guardStaleNanos: UInt64 = 500_000_000
    /// So jitter around the limit counts as one episode.
    private static let guardEpisodeGapNanos: UInt64 = 1_000_000_000

    /// Run on `echoQueue`.
    private func resetLagGuard() {
        guardStage = 0
        guardOverLimit = false
        guardEpisodes = 0
        guardUnderSince = 0
        guardDropChunks = 0
        guardDropSamples = 0
        guardVoxMs = 0
        guardVoxChunks = 0
    }

    private func runLagGuard(now: UInt64, isolator: VoxLockIsolator?) -> Bool {
        let lag = MicChainDiag.lagSeconds()
        guard lag > Self.guardLagSeconds else {
            if guardOverLimit {
                guardOverLimit = false
                guardUnderSince = now
            }
            reportGuardDrops(lag: lag)
            return false
        }
        if !guardOverLimit {
            guardOverLimit = true
            let newEpisode = guardEpisodes == 0 || now &- guardUnderSince >= Self.guardEpisodeGapNanos
            if newEpisode {
                guardEpisodes += 1
                let line = String(format: "mic guard WARN lag over limit: lag_s=%.2f (limit %.1f) episode=%d "
                                  + "voxlock=%@; dropping audio older than %.1f s; ",
                                  lag, Self.guardLagSeconds, guardEpisodes,
                                  isolator == nil ? "none" : (guardStage == 0 ? "on" : "bypassed"),
                                  Double(Self.guardStaleNanos) / 1e9)
                    + MicChainDiag.snapshot()
                Self.guardLog(line)
                if guardEpisodes >= Self.guardMaxEpisodes {
                    bypassVoxLock(isolator: isolator, reason: "lag_over_limit_\(guardEpisodes)_times", lag: lag)
                }
            }
        }
        return true
    }

    private func noteGuardDropped(chunks: Int, samples: Int) {
        guard chunks > 0 else { return }
        MicChainDiag.guardDropped(samples: samples)
        guardDropChunks += chunks
        guardDropSamples += samples
    }

    private func finishLagGuardPass(keptFreshChunks: Bool, isolator: VoxLockIsolator?) {
        guard keptFreshChunks, guardDropChunks > 0 else { return }
        let lag = MicChainDiag.lagSeconds()
        reportGuardDrops(lag: lag)
        if guardOverLimit, lag > Self.guardBypassLagSeconds {
            bypassVoxLock(isolator: isolator, reason: "lag_after_drop", lag: lag)
        }
    }

    private func reportGuardDrops(lag: Double) {
        guard guardDropChunks > 0 else { return }
        Self.guardLog(String(format: "mic guard drop chunks=%d dropped_ms=%.0f lag_s=%.2f voxlock=%@",
                             guardDropChunks, Double(guardDropSamples) / 16, lag,
                             guardStage == 0 ? "on" : "bypassed"))
        guardDropChunks = 0
        guardDropSamples = 0
    }

    private func bypassVoxLock(isolator: VoxLockIsolator?, reason: String, lag: Double) {
        guard guardStage == 0, let isolator else { return }
        guardStage = 1
        isolator.stop()
        let perChunk = guardVoxChunks > 0 ? guardVoxMs / Double(guardVoxChunks) : 0
        Self.guardLog(String(format: "mic guard bypass voxlock reason=%@ lag_s=%.2f voxlock_ms_per_chunk=%.0f "
                             + "(chunk is 256 ms; voxlock off until the next call); ",
                             reason, lag, perChunk) + MicChainDiag.snapshot())
    }

    private func noteGuardVoxLock(ms: Double) {
        guardVoxMs += ms
        guardVoxChunks += 1
    }

    private static func guardLog(_ line: String) {
        Trace.line(line)
        FileHandle.standardError.write(Data("[canvas voice] \(line)\n".utf8))
    }

    func useIsolator(_ next: VoxLockIsolator?) {
        lock.lock()
        let previous = isolator
        isolator = next
        lock.unlock()
        if previous !== next { previous?.stop() }
    }

    var hasEchoPath: Bool {
        lock.lock(); defer { lock.unlock() }
        return continuousRunning && echoCanceller != nil && echoReference != nil
    }

    func useVoiceSampleTap(_ tap: (@Sendable ([Float]) -> Void)?) {
        lock.lock()
        voiceSampleTap = tap
        lock.unlock()
    }

    // MARK: - Microphone recording

    private var recordingPlan: MicrophoneRecorder.Plan?
    private var recorder: MicrophoneRecorder?

    /// Call before `startContinuousCapture`.
    func useRecording(_ plan: MicrophoneRecorder.Plan?) {
        lock.lock()
        recordingPlan = plan
        lock.unlock()
    }

    /// Must equal `VadManager.chunkSize`: `processChunk` silently truncates longer chunks.
    static let continuousChunkSamples = 4_096
    /// At most 3 s waiting for a stalled reference, then process with the reference padded with silence.
    private static let maximumReferenceWaitSamples = 48_000

    /// One tap per bus, so this refuses (`alreadyCapturing`) rather than steal a push-to-talk turn's tap.
    func startContinuousCapture(
        onChunk: @escaping @Sendable (CapturedAudio) -> Void,
        onFatalError: @escaping @Sendable (String) -> Void
    ) throws {
        lock.lock()
        // Both halves: a re-entrant start would install a second tap on bus 0.
        guard !running, !continuousRunning else {
            lock.unlock()
            throw CaptureError.alreadyCapturing
        }
        continuousAccumulator.removeAll(keepingCapacity: true)
        continuousReferencePending.removeAll(keepingCapacity: true)
        echoStatsHops = 0
        echoStatsReferenceHops = 0
        echoStatsForcedChunks = 0
        echoStatsMicEnergy = 0
        echoStatsOutEnergy = 0
        echoStatsEchoChunks = 0
        echoStatsWindowStart = DispatchTime.now().uptimeNanoseconds
        let cancellerName = Self.cancellerName(echoCanceller, apple: usesAppleVoiceProcessing,
                                               isolated: isolator != nil)
        let isolatorInstalled = isolator != nil
        continuousOnChunk = onChunk
        continuousOnFatalError = onFatalError
        continuousRunning = true
        continuousEstablishing = true
        continuousGeneration &+= 1
        let generation = continuousGeneration
        continuousChunkCount = 0
        continuousSampleCount = 0
        continuousPeak = 0
        firstContinuousChunkLogged = false
        formatMismatchLogged = false
        conversionFailureLogged = false
        let plan = recordingPlan
        let wantsApple = usesAppleVoiceProcessing
        lock.unlock()

        // No player attaches to or starts the engine during this setup (`whileCaptureSetsUp`).
        CaptureStartStage.set("setup_gate")
        try sharedEngine.whileCaptureSetsUp {
            // The gate can open after the watchdog failed this call; such a start sets nothing up.
            if isAbandoned(generation) {
                CaptureStartStage.set("abandoned")
                Self.recordingLog("continuous capture start abandoned before the engine setup: its call ended")
                throw CaptureError.startAbandoned
            }
            CaptureStartStage.set("engine_prepare")
            // Replaced before the observer registers, so its `.replaced` is not taken for a device change.
            _ = engineForVoiceProcessing(wantsApple)

            // Apple accepts `setVoiceProcessingEnabled` only on a stopped engine, so a running engine in another mode is replaced;
            // `.replaced` makes `VoiceModel` cut a reply still playing.
            let pathAction = prepareEngineForCapture(wantsApple: wantsApple)

            if let plan {
                let device = AVCaptureDevice.default(for: .audio)?.localizedName
                let started = MicrophoneRecorder(plan: plan, inputDeviceName: device)
                lock.lock(); recorder = started; lock.unlock()
            }

            Self.recordingLog("continuous capture starting authorization="
                              + "\(Self.authorizationDescription(AVCaptureDevice.authorizationStatus(for: .audio)))")
            Self.recordingLog("echo canceller in use: \(cancellerName) isolator=\(isolatorInstalled ? "installed" : "none")")

            // Registered before `establishContinuousAudioPath()`, whose AEC enable can itself post a configuration change.
            continuousObserver = sharedEngine.observe { [weak self] change in
                guard change == .configurationChanged else { return }
                self?.handleContinuousConfigurationChange()
            }

            Self.recordingLog("continuous capture engine running=\(pathAction.wasRunning) "
                              + "attached_players=\(pathAction.attachedPlayers) "
                              + "vp_mode=\(pathAction.mode) action=\(pathAction.action)")
            CaptureStartStage.set("establish")
            do {
                if isAbandoned(generation) { throw CaptureError.startAbandoned }
                try establishContinuousAudioPath()
                // Checked and cleared under one lock, so a later abandon does nothing.
                lock.lock()
                let current = continuousGeneration == generation
                if current { continuousEstablishing = false }
                lock.unlock()
                if !current { throw CaptureError.startAbandoned }
            } catch {
                CaptureStartStage.set("failed")
                if let continuousObserver {
                    sharedEngine.stopObserving(continuousObserver)
                    self.continuousObserver = nil
                }
                // Replaced, not just stopped: a half-started engine refuses every later `start()`, players' included.
                let failedEngine = currentEngine()
                failedEngine.inputNode.removeTap(onBus: 0)
                lock.lock(); engineVoiceProcessing = nil; lock.unlock()
                let fresh = sharedEngine.replace()
                PlaybackDiag.log("capture start failed; engine replaced old=\(PlaybackDiag.id(failedEngine)) "
                    + "new=\(PlaybackDiag.id(fresh)) error=\(error.localizedDescription)")
                Self.recordingLog("continuous capture failed to start; engine replaced "
                                  + "(\(error.localizedDescription))")
                lock.lock()
                // An abandoned start leaves the flags to the current start.
                if continuousGeneration == generation {
                    continuousRunning = false
                    continuousEstablishing = false
                    continuousOnChunk = nil
                    continuousOnFatalError = nil
                }
                let failedRecorder = recorder
                recorder = nil
                lock.unlock()
                failedRecorder?.finish()
                throw error
            }
        }

        lock.lock()
        continuousEstablishing = false
        lastLivenessRestartNanos = 0
        livenessSkipLogged = false
        lock.unlock()
        startSilenceWatch()
        CaptureStartStage.set("established")
        Self.recordingLog("continuous capture started")
        beginChainDiagnostics()
    }

    private func beginChainDiagnostics() {
        lock.lock()
        let canceller = echoCanceller
        let reference = echoReference
        let isolator = isolator
        let apple = usesAppleVoiceProcessing
        lock.unlock()
        echoQueue.async { [self] in
            resetLagGuard()
            echoArrivedAt.removeAll()
        }
        let format = currentEngine().inputNode.outputFormat(forBus: 0)
        let localVQE = canceller as? LocalVQEEchoCanceller
        let recording = CallAudioRecorder.enabled
        var chain = "canceller=\(Self.cancellerName(canceller, apple: apple, isolated: isolator != nil))"
        chain += apple && isolator != nil ? "(apple-voxlock)" : ""
        chain += " apple_vp=\(apple ? "on" : "off")"
        chain += " localvqe=" + (localVQE.map { "\($0.model.logName) threads=2 hop_samples=\(EchoReferenceAligner.hopSamples) hop_ms=16" } ?? "none")
        chain += " voxlock=" + (isolator.map { "threads=\($0.threads) warm_queue=canvas.voxlock.warm(user-initiated)" } ?? "none")
        chain += " input_rate=\(Int(format.sampleRate)) input_channels=\(format.channelCount)"
        chain += " tap_buffer_frames=4096 tap_thread=audio-render target_rate=\(Int(Self.targetSampleRate))"
        chain += " chunk_samples=\(Self.continuousChunkSamples) chunk_ms=256"
        chain += " reference_hold_limit_ms=\(Self.maximumReferenceWaitSamples / 16)"
        chain += " echo_queue=" + (canceller != nil || isolator != nil
            ? "canvas.microphone.echo(serial,user-interactive)" : "none(delivered on tap thread)")
        chain += String(format: " lag_guard=drop audio older than %.1fs over %.1fs lag, bypass voxlock "
                        + "if over %.1fs after drops or %d episodes",
                        Double(Self.guardStaleNanos) / 1e9, Self.guardLagSeconds,
                        Self.guardBypassLagSeconds, Self.guardMaxEpisodes)
        chain += " recording=" + (recording ? "on" : "off")
        var recorder: CallAudioRecorder?
        if recording {
            recorder = CallAudioRecorder(chainDescription: chain)
            if let recorder { chain += " recording_folder=\(recorder.directory.path)" }
        }
        MicChainDiag.setProbes(
            reference: reference.map { bus in { @Sendable in bus.availableReferenceSamples } },
            isolator: isolator.map { iso in { @Sendable in iso.diagnostics } })
        MicChainDiag.begin(chain: chain, recorder: recorder)
        if let recorder { Trace.line("mic recording on folder=\(recorder.directory.path)") }
    }

    /// Verifies `engine.isRunning`: `installTap` succeeds on a stopped engine. Shared by start and configuration change,
    /// because the engine stops and uninitializes itself before that notification posts.
    private func establishContinuousAudioPath() throws {
        let engine = currentEngine()
        let input = engine.inputNode

        // Re-applied on every path: the engine's stop discards it. Off when our own canceller is selected.
        lock.lock()
        let wantsApple = usesAppleVoiceProcessing
        lock.unlock()
        do {
            try input.setVoiceProcessingEnabled(wantsApple)
        } catch {
            throw CaptureError.echoCancellationUnavailable(error.localizedDescription)
        }
        PlaybackDiag.log("capture establish step=voice-processing-set wants_apple=\(wantsApple) "
            + "current=\(sharedEngine.engine === engine) \(diagEngineState(engine, inputVP: wantsApple))")
        lock.lock()
        if sharedEngine.engine === engine { engineVoiceProcessing = wantsApple }
        lock.unlock()

        try installContinuousTap()
        // Output path wired before start so a later player joins a running graph; not under Apple voice processing, where it fails with -10875.
        if !wantsApple { _ = engine.mainMixerNode }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        // Verified, not assumed: `start()` not throwing does not mean running.
        guard engine.isRunning else {
            input.removeTap(onBus: 0)
            throw CaptureError.engineFailed("the engine did not report running after start()")
        }
        PlaybackDiag.log("capture establish step=started current=\(sharedEngine.engine === engine) "
            + "\(diagEngineState(engine, inputVP: wantsApple))")
        let runningFormat = input.outputFormat(forBus: 0)
        if Self.bufferTraceEnabled {
            Self.recordingLog("tap installed \(Self.inputDeviceDescription(input)) vp=\(wantsApple) "
                              + "engine_running=\(engine.isRunning) "
                              + "output_device_attached=\(engine.outputNode.engine != nil)")
        }
        // No buffer within 3 s restarts the engine.
        lock.lock()
        let before = liveBufferTotal
        lastAudibleNanos = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
        livenessQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let total = self.liveBufferTotal; self.lock.unlock()
            let buffers = total - before
            Self.recordingLog("tap check 3 s after start: buffers=\(buffers) engine_running="
                              + "\(engine.isRunning) \(Self.inputDeviceDescription(input))")
            guard buffers == 0, self.currentEngine() === engine else { return }
            if self.sharedEngine.isOutputPlaying {
                self.lock.lock(); self.deferredNoBuffersBaseline = total; self.lock.unlock()
                self.noteDeferral(reason: "no_buffers", detail: "buffers_in_3s=0")
                return
            }
            self.restartForLiveness(reason: "no_buffers", detail: "buffers_in_3s=0")
        }
        Self.recordingLog("audio engine running input_rate=\(Int(runningFormat.sampleRate))Hz "
                          + "input_channels=\(runningFormat.channelCount) "
                          + "target_rate=\(Int(Self.targetSampleRate))Hz "
                          + "apple_voice_processing=\(wantsApple)")
        // Logged because AGC and speaker volume decide how much residual echo Apple's canceller leaves.
        if wantsApple {
            let volume = Self.defaultOutputVolume().map { String(format: "%.2f", $0) } ?? "unknown"
            Self.recordingLog("voice processing agc=\(input.isVoiceProcessingAGCEnabled) "
                              + "bypassed=\(input.isVoiceProcessingBypassed) "
                              + "ducking=\(input.voiceProcessingOtherAudioDuckingConfiguration.duckingLevel.rawValue) "
                              + "output_volume=\(volume)")
        }
    }

    private static func defaultOutputVolume() -> Float? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        var volume: Float32 = 0
        size = UInt32(MemoryLayout<Float32>.size)
        address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr else { return nil }
        return volume
    }

    /// Idempotent: always removes any existing tap on bus 0 first.
    private func installContinuousTap() throws {
        let input = currentEngine().inputNode
        input.removeTap(onBus: 0)

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Self.targetSampleRate,
            channels: 1, interleaved: false
        ) else {
            throw CaptureError.converterUnavailable("could not build a 16 kHz mono format")
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CaptureError.converterUnavailable("no converter from \(inputFormat.sampleRate) Hz")
        }
        // Voice processing can make the input 5 channels; 5 → 1 conversion with no channel map silently writes zeros. Map channel 0.
        if inputFormat.channelCount > 1 {
            converter.channelMap = [0]
        }

        // `nil` format: a stale snapshot aborts AVFAudio ("tap format not matching"). Mismatched buffers are dropped downstream.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            self.appendContinuous(buffer, through: converter, to: targetFormat)
        }
    }

    /// Reruns the full path setup (the engine stopped itself); on failure tears down and reports via `onFatalError`.
    /// The stand-down check and claim happen under one lock acquisition.
    private func handleContinuousConfigurationChange() {
        Self.recordingLog("audio engine configuration changed; rebuilding continuous capture")
        PlaybackDiag.log("capture config-change-handler \(diagEngineState(currentEngine()))")
        lock.lock()
        continuousAccumulator.removeAll(keepingCapacity: false)
        continuousReferencePending.removeAll(keepingCapacity: false)
        let stillRunning = continuousRunning
        let alreadyEstablishing = continuousEstablishing
        if stillRunning, !alreadyEstablishing {
            continuousEstablishing = true
        }
        lock.unlock()
        guard stillRunning, !alreadyEstablishing else { return }

        do {
            try establishContinuousAudioPath()
            lock.lock(); continuousEstablishing = false; lock.unlock()
            Self.recordingLog("continuous capture recovered after audio configuration change")
            PlaybackDiag.log("capture config-change-handler recovered \(diagEngineState(currentEngine()))")
        } catch {
            abandonContinuousCapture(
                report: "continuous capture: lost the microphone after a configuration change and could "
                    + "not recover — \(error.localizedDescription)",
                message: "The microphone stopped working after an audio device change.")
        }
    }

    private func abandonContinuousCapture(report: String, message: String) {
        stopSilenceWatch()
        lock.lock()
        continuousRunning = false
        continuousEstablishing = false
        let handler = continuousOnFatalError
        continuousOnFatalError = nil
        continuousOnChunk = nil
        let lostRecorder = recorder
        recorder = nil
        lock.unlock()
        lostRecorder?.finish()
        // Replaced, not stopped, as for a failed start. Observer first, so this `.replaced` is not taken for a device change.
        if let continuousObserver {
            sharedEngine.stopObserving(continuousObserver)
            self.continuousObserver = nil
        }
        currentEngine().inputNode.removeTap(onBus: 0)
        lock.lock(); engineVoiceProcessing = nil; lock.unlock()
        let fresh = sharedEngine.replace()
        PlaybackDiag.log("capture recovery failed; engine replaced new=\(PlaybackDiag.id(fresh))")
        FileHandle.standardError.write(Data("[canvas voice] \(report)\n".utf8))
        handler?(message)
    }

    // MARK: Liveness restart

    private func noteLiveness(_ buffer: AVAudioPCMBuffer) {
        var audible = buffer.floatChannelData == nil
        if let channels = buffer.floatChannelData {
            let frames = Int(buffer.frameLength)
            scan: for channel in 0..<Int(buffer.format.channelCount) {
                let samples = channels[channel]
                for index in 0..<frames where samples[index] != 0 {
                    audible = true
                    break scan
                }
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        liveBufferTotal += 1
        if audible { lastAudibleNanos = now }
        lock.unlock()
    }

    private func startSilenceWatch() {
        stopSilenceWatch()
        let timer = DispatchSource.makeTimerSource(queue: livenessQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            // Never cut output: a due restart is deferred until playback ends.
            let playing = self.sharedEngine.isOutputPlaying
            self.lock.lock()
            if playing { self.lastOutputPlayingNanos = now }
            let running = self.continuousRunning && !self.continuousEstablishing
            let silent = Double(now &- self.lastAudibleNanos) / 1e9
            let silentIdle = Double(now &- max(self.lastAudibleNanos, self.lastOutputPlayingNanos)) / 1e9
            let baseline = self.deferredNoBuffersBaseline
            let total = self.liveBufferTotal
            if !playing { self.deferredNoBuffersBaseline = nil }
            if !playing, silentIdle < Self.silenceRestartSeconds, baseline == nil { self.deferralLogged = nil }
            self.lock.unlock()
            guard running else { return }
            if playing {
                if silent >= Self.silenceRestartSeconds {
                    self.noteDeferral(reason: "digital_silence",
                                      detail: "silent_s=\(String(format: "%.1f", silent))")
                }
                return
            }
            if let baseline {
                if total == baseline {
                    self.restartForLiveness(reason: "no_buffers", detail: "buffers_since_check=0 rechecked_after_playback=true")
                    return
                }
                Self.recordingLog("microphone engine restart dropped reason=no_buffers buffers_since_check="
                                  + "\(total - baseline) rechecked_after_playback=true")
            }
            guard silentIdle >= Self.silenceRestartSeconds else { return }
            self.restartForLiveness(reason: "digital_silence",
                                    detail: "silent_s=\(String(format: "%.1f", silentIdle)) nothing_playing=true")
        }
        lock.lock(); silenceWatch = timer; lock.unlock()
        timer.resume()
    }

    private func noteDeferral(reason: String, detail: String) {
        lock.lock()
        let first = deferralLogged != reason
        deferralLogged = reason
        lock.unlock()
        guard first else { return }
        Self.recordingLog("microphone engine restart deferred reason=\(reason) \(detail) output_playing=true")
    }

    private func stopSilenceWatch() {
        lock.lock()
        let timer = silenceWatch
        silenceWatch = nil
        lock.unlock()
        timer?.cancel()
    }

    /// At most once per 30 s.
    private func restartForLiveness(reason: String, detail: String) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard continuousRunning, !continuousEstablishing else { lock.unlock(); return }
        let sinceLast = lastLivenessRestartNanos == 0 ? Double.infinity
            : Double(now &- lastLivenessRestartNanos) / 1e9
        if sinceLast < Self.livenessRestartSpacingSeconds {
            let logSkip = !livenessSkipLogged
            livenessSkipLogged = true
            lock.unlock()
            if logSkip {
                Self.recordingLog("microphone engine restart skipped reason=\(reason) \(detail) "
                                  + "last_restart_s_ago=\(Int(sinceLast)) spacing_s=\(Int(Self.livenessRestartSpacingSeconds))")
            }
            return
        }
        if sharedEngine.isOutputPlaying {
            lock.unlock()
            noteDeferral(reason: reason, detail: detail)
            return
        }
        lastLivenessRestartNanos = now
        livenessSkipLogged = false
        deferralLogged = nil
        continuousEstablishing = true
        continuousAccumulator.removeAll(keepingCapacity: true)
        continuousReferencePending.removeAll(keepingCapacity: true)
        let wantsApple = usesAppleVoiceProcessing
        lock.unlock()
        let old = currentEngine()
        Self.recordingLog("microphone engine restart reason=\(reason) \(detail) "
                          + "output_playing=\(sharedEngine.isOutputPlaying) apple_voice_processing=\(wantsApple) "
                          + "\(Self.inputDeviceDescription(old.inputNode))")
        do {
            // Stop and start the same engine, not a new one: a fresh engine leaves the next player disconnected and `play()` crashes.
            let proceeded = try sharedEngine.whileCaptureSetsUp { () throws -> Bool in
                if sharedEngine.isOutputPlaying { return false }
                old.inputNode.removeTap(onBus: 0)
                old.stop()
                PlaybackDiag.log("capture liveness restart engine=\(PlaybackDiag.id(old)) stopped; starting again")
                try establishContinuousAudioPath()
                return true
            }
            if !proceeded {
                lock.lock()
                continuousEstablishing = false
                lastLivenessRestartNanos = 0
                lock.unlock()
                noteDeferral(reason: reason, detail: detail + " started_during_restart=true")
                return
            }
            lock.lock()
            continuousEstablishing = false
            lastAudibleNanos = DispatchTime.now().uptimeNanoseconds
            lock.unlock()
            Self.recordingLog("microphone engine restarted reason=\(reason) "
                              + "\(Self.inputDeviceDescription(currentEngine().inputNode))")
        } catch {
            Self.recordingLog("microphone engine restart failed reason=\(reason) error=\(error.localizedDescription)")
            abandonContinuousCapture(
                report: "continuous capture: the microphone restart (\(reason)) failed — \(error.localizedDescription)",
                message: "The microphone stopped delivering audio and could not be restarted.")
        }
    }

    /// Safe when not running. Also abandons a start still waiting for the gate; takes only the lock, never waits.
    /// - Returns: true when a start was abandoned.
    @discardableResult
    func abandonPendingContinuousStart() -> Bool {
        lock.lock()
        guard continuousRunning, continuousEstablishing else {
            lock.unlock()
            return false
        }
        continuousGeneration &+= 1
        continuousRunning = false
        continuousEstablishing = false
        continuousOnChunk = nil
        continuousOnFatalError = nil
        lock.unlock()
        Self.recordingLog("continuous capture start abandoned: the call start watchdog ended the call")
        return true
    }

    private func isAbandoned(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return continuousGeneration != generation
    }

    func stopContinuousCapture() {
        lock.lock()
        let wasRunning = continuousRunning
        let chunkCount = continuousChunkCount
        let sampleCount = continuousSampleCount
        let peak = continuousPeak
        continuousRunning = false
        continuousEstablishing = false
        continuousOnChunk = nil
        continuousOnFatalError = nil
        continuousAccumulator.removeAll(keepingCapacity: false)
        continuousReferencePending.removeAll(keepingCapacity: false)
        let finishedRecorder = recorder
        recorder = nil
        lock.unlock()
        IsolationClock.noteCaptureDelay(ms: 0)
        stopSilenceWatch()
        MicChainDiag.end()

        finishedRecorder?.finish()
        guard wasRunning else { return }
        Self.recordingLog("continuous capture stopping chunks=\(chunkCount) "
                          + "duration_ms=\(Int(Double(sampleCount) / Self.targetSampleRate * 1_000)) "
                          + "peak=\(String(format: "%.4f", peak))")
        let engine = currentEngine()
        engine.inputNode.removeTap(onBus: 0)
        if let continuousObserver {
            sharedEngine.stopObserving(continuousObserver)
            self.continuousObserver = nil
        }
        // Voice processing is never turned off on an engine (the next start fails with -10868); that engine is replaced instead,
        // cutting a reply still playing on it through `SharedAudioEngine.Change.replaced`.
        lock.lock()
        let replace = engineVoiceProcessing == true && sharedEngine.engine === engine
        if replace { engineVoiceProcessing = nil }
        lock.unlock()
        if replace {
            sharedEngine.replace()
            Self.recordingLog("microphone engine replaced after a voice-processing capture")
            GuideTourTap.post("engine_replaced", [:])
        } else {
            sharedEngine.stopUnlessPlaying()
        }
    }

    /// Hands off only full `continuousChunkSamples` chunks; leftovers wait in `continuousAccumulator`.
    private func appendContinuous(_ buffer: AVAudioPCMBuffer, through converter: AVAudioConverter, to format: AVAudioFormat) {
        let tapNanos = DispatchTime.now().uptimeNanoseconds
        noteLiveness(buffer)
        if Self.bufferTraceEnabled { traceRawBuffer(buffer) }
        guard buffer.format.sampleRate == converter.inputFormat.sampleRate,
              buffer.format.channelCount == converter.inputFormat.channelCount
        else {
            logFormatMismatchOnce(buffer: buffer, converter: converter)
            MicChainDiag.tapDropped()
            return
        }

        let ratio = format.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] else {
            logConversionFailureOnce(error?.localizedDescription ?? "empty converted buffer")
            MicChainDiag.tapDropped()
            return
        }
        let converted = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        MicChainDiag.tap(samples: converted.count,
                         convertMs: Double(DispatchTime.now().uptimeNanoseconds &- tapNanos) / 1e6)
        MicChainDiag.record(.micRaw, samples: converted)
        let peak = converted.reduce(Float.zero) { max($0, abs($1)) }
        if Self.bufferTraceEnabled {
            let squares = converted.reduce(Double.zero) { $0 + Double($1) * Double($1) }
            lock.lock()
            bufferTraceConvertedSquares += squares
            bufferTraceConvertedFrames += converted.count
            lock.unlock()
        }

        lock.lock()
        guard continuousRunning, let onChunk = continuousOnChunk else { lock.unlock(); return }
        continuousChunkCount += 1
        continuousSampleCount += converted.count
        continuousPeak = max(continuousPeak, peak)
        let logFirstChunk = !firstContinuousChunkLogged
        firstContinuousChunkLogged = true
        continuousAccumulator.append(contentsOf: converted)
        var chunks: [CapturedAudio] = []
        while continuousAccumulator.count >= Self.continuousChunkSamples {
            let chunkSamples = Array(continuousAccumulator.prefix(Self.continuousChunkSamples))
            continuousAccumulator.removeFirst(Self.continuousChunkSamples)
            chunks.append(CapturedAudio(samples: chunkSamples, sampleRate: Self.targetSampleRate))
        }
        let canceller = echoCanceller
        let reference = echoReference
        let recorder = recorder
        let appleIsolator = (canceller == nil || reference == nil) ? isolator : nil
        // Only without a canceller; with one, the echo queue owns held chunks.
        var pendingReferenceChunks: [CapturedAudio] = []
        if canceller == nil || reference == nil {
            pendingReferenceChunks = continuousReferencePending
            continuousReferencePending.removeAll(keepingCapacity: true)
        }
        lock.unlock()

        if logFirstChunk {
            // The tap is realtime: log from a utility queue, once per recording.
            let message = "first converted audio chunk samples=\(converted.count) "
                + "peak=\(String(format: "%.4f", peak)) tap_qos=\(qos_class_self().rawValue)"
            DispatchQueue.global(qos: .utility).async { Self.recordingLog(message) }
        }

        // Cancel here: the VAD, recogniser and barge-in gate must all see the same cancelled signal. Every chunk goes through
        // the canceller while a LocalVQE mode is on (its delay estimator needs ~3.5 s of continuous stream). A nil reference
        // means a reply is playing and the tap is behind: the chunk waits, and every later chunk waits behind it.
        if let canceller, let reference {
            // Off the tap thread: ggml workers inherit the caller's QoS, and on the tap thread the mic fell 2.6× behind real time.
            let ready = chunks
            MicChainDiag.echoEnqueued(samples: ready.reduce(0) { $0 + $1.samples.count })
            echoQueue.async { [self] in
                cancelEcho(ready, readyAt: tapNanos, canceller: canceller, reference: reference,
                           recorder: recorder, onChunk: onChunk)
            }
            return
        } else if let appleIsolator, usesAppleVoiceProcessing {
            let ready = pendingReferenceChunks + chunks
            for chunk in ready { recorder?.append(mic: chunk.samples, reference: nil, processed: nil) }
            MicChainDiag.echoEnqueued(samples: ready.reduce(0) { $0 + $1.samples.count })
            echoQueue.async { [self] in
                isolateOnly(ready, readyAt: tapNanos, isolator: appleIsolator, onChunk: onChunk)
            }
            return
        } else if !pendingReferenceChunks.isEmpty {
            // Config changed with audio pending: keep it so a stale LocalVQE queue does not eat an utterance.
            chunks = pendingReferenceChunks + chunks
            for chunk in chunks { recorder?.append(mic: chunk.samples, reference: nil, processed: nil) }
        } else if let recorder {
            for chunk in chunks { recorder.append(mic: chunk.samples, reference: nil, processed: nil) }
        }

        for chunk in chunks {
            MicChainDiag.record(.afterCanceller, samples: chunk.samples)
            MicChainDiag.delivered(samples: chunk.samples.count)
        }

        // Outside the lock: `onChunk` runs caller code that may re-enter this instance.
        for chunk in chunks { onChunk(chunk) }
    }

    private func cancelEcho(
        _ chunks: [CapturedAudio],
        readyAt: UInt64,
        canceller: any EchoCancelling,
        reference: EchoReferenceBus,
        recorder: MicrophoneRecorder?,
        onChunk: @Sendable (CapturedAudio) -> Void
    ) {
        let callStart = DispatchTime.now().uptimeNanoseconds
        MicChainDiag.noteQoS(stage: "echo")
        MicChainDiag.echoArrived(chunks: chunks.count, samples: chunks.reduce(0) { $0 + $1.samples.count },
                                 waitMs: Double(callStart &- readyAt) / 1e6)
        var chunks = chunks
        lock.lock()
        let guardIsolator = isolator
        lock.unlock()
        var droppedNew = false
        if runLagGuard(now: callStart, isolator: guardIsolator) {
            // Take their reference too, so the far end stays aligned with the microphone.
            lock.lock()
            var held = continuousReferencePending
            var staleHeld = 0
            if echoReadyAt.count == held.count {
                while staleHeld < held.count, callStart &- echoReadyAt[staleHeld] > Self.guardStaleNanos {
                    staleHeld += 1
                }
            }
            let goneHeld = Array(held.prefix(staleHeld))
            if staleHeld > 0 {
                held.removeFirst(staleHeld)
                continuousReferencePending = held
            }
            lock.unlock()
            if staleHeld > 0 {
                echoReadyAt.removeFirst(staleHeld)
                echoArrivedAt.removeFirst(min(staleHeld, echoArrivedAt.count))
                Self.skipReference(for: goneHeld, reference: reference)
                noteGuardDropped(chunks: goneHeld.count, samples: goneHeld.reduce(0) { $0 + $1.samples.count })
            }
            if !chunks.isEmpty, callStart &- readyAt > Self.guardStaleNanos {
                Self.skipReference(for: chunks, reference: reference)
                noteGuardDropped(chunks: chunks.count, samples: chunks.reduce(0) { $0 + $1.samples.count })
                chunks = []
                droppedNew = true
            }
        }
        finishLagGuardPass(keptFreshChunks: !chunks.isEmpty && !droppedNew, isolator: guardIsolator)
        var processedIndex = 0
        func noteReference(hops: Int, renderedHops: Int, forced: Bool, inFlight: Bool) {
            let arrived = processedIndex < echoArrivedAt.count ? echoArrivedAt[processedIndex] : callStart
            processedIndex += 1
            MicChainDiag.reference(
                waitMs: Double(DispatchTime.now().uptimeNanoseconds &- arrived) / 1e6,
                held: arrived < callStart, forced: forced, hops: hops, renderedHops: renderedHops,
                missingHops: inFlight ? max(0, hops - renderedHops) : 0)
        }
        var delivered: [CapturedAudio] = []
        var waiting: [CapturedAudio] = []
        var hopsProcessed = 0
        var referenceHops = 0
        var forcedChunks = 0
        var micEnergy = 0.0
        var outEnergy = 0.0
        var echoChunks = 0
        lock.lock()
        let isolator = isolator
        let sampleTap = voiceSampleTap
        lock.unlock()
        var isolationMs: [Double] = []
        /// Returns as many samples as it is given.
        func isolate(_ cleaned: [Float], replyPlaying: Bool) -> [Float] {
            sampleTap?(cleaned)
            guard let isolator, guardStage == 0 else { return cleaned }
            let began = DispatchTime.now().uptimeNanoseconds
            let voice = isolator.process(cleaned, replyPlaying: replyPlaying)
            let spent = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1e6
            isolationMs.append(spent)
            MicChainDiag.voxLock(samples: cleaned.count, ms: spent)
            noteGuardVoxLock(ms: spent)
            return voice
        }
        func cancel(_ chunk: CapturedAudio, far: (samples: [Float], referenceHops: Int),
                    forced: Bool = false) -> CapturedAudio {
            let hops = chunk.samples.count / EchoReferenceAligner.hopSamples
            noteReference(hops: hops, renderedHops: far.referenceHops, forced: forced,
                          inFlight: reference.isReplyInFlight)
            hopsProcessed += hops
            referenceHops += far.referenceHops
            let lvqeStart = DispatchTime.now().uptimeNanoseconds
            let cleaned = canceller.process(near: chunk.samples, far: far.samples)
            let lvqeMs = Double(DispatchTime.now().uptimeNanoseconds &- lvqeStart) / 1e6
            var chunkMic = 0.0, chunkOut = 0.0
            let echo = far.referenceHops > 0 && !far.samples.isEmpty
                && Self.sumOfSquares(far.samples) / Double(far.samples.count) > Self.erleReferenceFloor
            if echo {
                chunkMic = Self.sumOfSquares(chunk.samples)
                chunkOut = Self.sumOfSquares(cleaned)
                micEnergy += chunkMic
                outEnergy += chunkOut
                echoChunks += 1
            }
            MicChainDiag.localVQE(samples: chunk.samples.count, ms: lvqeMs, echo: echo,
                                  micEnergy: chunkMic, outEnergy: chunkOut)
            MicChainDiag.record(.reference, samples: far.samples)
            MicChainDiag.record(.afterCanceller, samples: cleaned)
            let voice = isolate(cleaned, replyPlaying: far.referenceHops > 0 || reference.isReplyInFlight)
            // Written with its own reference, so a chunk held for a late reference stays aligned across files.
            recorder?.append(mic: chunk.samples, reference: far.samples, processed: cleaned,
                             isolated: isolator == nil ? nil : voice)
            return CapturedAudio(samples: voice, sampleRate: chunk.sampleRate)
        }
        func passRaw(_ chunk: CapturedAudio) -> CapturedAudio {
            noteReference(hops: 0, renderedHops: 0, forced: false, inFlight: false)
            MicChainDiag.record(.reference, samples: [Float](repeating: 0, count: chunk.samples.count))
            MicChainDiag.record(.afterCanceller, samples: chunk.samples)
            let voice = isolate(chunk.samples, replyPlaying: reference.isReplyInFlight)
            recorder?.append(mic: chunk.samples, reference: nil, processed: chunk.samples,
                             isolated: isolator == nil ? nil : voice)
            return CapturedAudio(samples: voice, sampleRate: chunk.sampleRate)
        }
        lock.lock()
        let pendingReferenceChunks = continuousReferencePending
        continuousReferencePending.removeAll(keepingCapacity: true)
        lock.unlock()
        if echoReadyAt.count != pendingReferenceChunks.count {
            let now = DispatchTime.now().uptimeNanoseconds
            echoReadyAt = [UInt64](repeating: now, count: pendingReferenceChunks.count)
        }
        echoReadyAt += [UInt64](repeating: readyAt, count: chunks.count)
        if echoArrivedAt.count != pendingReferenceChunks.count {
            echoArrivedAt = [UInt64](repeating: callStart, count: pendingReferenceChunks.count)
        }
        echoArrivedAt += [UInt64](repeating: callStart, count: chunks.count)
        for chunk in pendingReferenceChunks + chunks {
            let hops = chunk.samples.count / EchoReferenceAligner.hopSamples
            guard hops > 0, chunk.samples.count % EchoReferenceAligner.hopSamples == 0 else {
                if waiting.isEmpty { delivered.append(passRaw(chunk)) } else { waiting.append(chunk) }
                continue
            }
            if waiting.isEmpty,
               let far = reference.takeReferenceOrSilence(hops: hops, holdForLateReference: true) {
                delivered.append(cancel(chunk, far: far))
            } else {
                waiting.append(chunk)
            }
        }

        // A stalled output tap must not freeze the mic: past 3 s, process with the reference padded with silence.
        var waitingSamples = waiting.reduce(0) { $0 + $1.samples.count }
        while waitingSamples > Self.maximumReferenceWaitSamples, !waiting.isEmpty {
            let oldest = waiting.removeFirst()
            waitingSamples -= oldest.samples.count
            let hops = oldest.samples.count / EchoReferenceAligner.hopSamples
            if hops > 0, oldest.samples.count % EchoReferenceAligner.hopSamples == 0,
               let far = reference.takeReferenceOrSilence(hops: hops, holdForLateReference: false) {
                delivered.append(cancel(oldest, far: far, forced: true))
                forcedChunks += 1
            } else {
                delivered.append(passRaw(oldest))
            }
        }

        lock.lock()
        if continuousRunning {
            continuousReferencePending = waiting
        } else {
            delivered.append(contentsOf: waiting)
        }
        echoStatsHops += hopsProcessed
        echoStatsReferenceHops += referenceHops
        echoStatsForcedChunks += forcedChunks
        echoStatsMicEnergy += micEnergy
        echoStatsOutEnergy += outEnergy
        echoStatsEchoChunks += echoChunks
        let now = DispatchTime.now().uptimeNanoseconds
        let deliveredReady = echoReadyAt.prefix(delivered.count)
        echoReadyAt.removeFirst(deliveredReady.count)
        echoArrivedAt.removeFirst(min(delivered.count, echoArrivedAt.count))
        MicChainDiag.held(samples: continuousRunning ? waiting.reduce(0) { $0 + $1.samples.count } : 0)
        let delays = deliveredReady.map { Double(now &- $0) / 1e6 }
        if let latest = delays.last { IsolationClock.noteCaptureDelay(ms: latest) }
        if isolator != nil {
            isolationDelayMs += delays
            for (index, delay) in delays.enumerated() where index < isolationMs.count {
                IsolationClock.record(isolationMs: isolationMs[index], addedDelayMs: delay)
            }
        }
        let elapsed = Double(now &- echoStatsWindowStart) / 1e9
        var statsLine: String?
        if elapsed >= Self.echoStatsIntervalSeconds {
            let timing = (canceller as? LocalVQEEchoCanceller)?.takeTiming()
            let mode = (canceller as? LocalVQEEchoCanceller)?.model.logName ?? "\(type(of: canceller))"
            statsLine = String(
                format: "[canvas voice] localvqe mode=%@ window=%.1fs hops=%d "
                    + "reference=%d zero=%d held-limit=%d chunks waiting=%d "
                    + "mean=%.2fms max=%.2fms per 16ms hop (timed hops=%d)",
                mode, elapsed, echoStatsHops, echoStatsReferenceHops,
                echoStatsHops - echoStatsReferenceHops, echoStatsForcedChunks, waiting.count,
                timing?.meanMs ?? 0, timing?.maxMs ?? 0, timing?.hops ?? 0
            )
            if echoStatsEchoChunks > 0, echoStatsMicEnergy > 0 {
                let erle = 10 * log10(echoStatsMicEnergy / max(echoStatsOutEnergy, 1e-12))
                statsLine! += String(format: "\n[canvas voice] localvqe erle_db=%.1f echo_chunks=%d",
                                     erle, echoStatsEchoChunks)
            }
            // A mean over the hop budget, or fewer hops than wall time, means the canceller cannot keep up.
            let meanMs = timing?.meanMs ?? 0
            let audioSeconds = Double(echoStatsHops * EchoReferenceAligner.hopSamples)
                / EchoReferenceAligner.sampleRate
            if meanMs > LocalVQEEchoCanceller.hopBudgetMs || audioSeconds < elapsed * 0.9 {
                statsLine! += String(
                    format: "\n[canvas voice] localvqe falling behind real time: mean %.2fms "
                        + "per hop against a %.0fms budget, %.1fs of audio processed in %.1fs",
                    meanMs, LocalVQEEchoCanceller.hopBudgetMs, audioSeconds, elapsed)
            }
            if let isolator {
                statsLine! += "\n" + Self.isolationStatsLine(
                    isolator.takeStats(), delays: isolationDelayMs, elapsed: elapsed)
                isolationDelayMs.removeAll(keepingCapacity: true)
            }
            echoStatsHops = 0
            echoStatsReferenceHops = 0
            echoStatsForcedChunks = 0
            echoStatsMicEnergy = 0
            echoStatsOutEnergy = 0
            echoStatsEchoChunks = 0
            echoStatsWindowStart = now
        }
        lock.unlock()
        if let statsLine {
            // Also to the board log: stderr alone never reaches saral-*.jsonl.
            DispatchQueue.global(qos: .utility).async {
                MicChainDiag.stderrAndLog(statsLine)
            }
        }
        for chunk in delivered {
            MicChainDiag.delivered(samples: chunk.samples.count)
            onChunk(chunk)
        }
    }

    private func isolateOnly(
        _ chunks: [CapturedAudio], readyAt: UInt64, isolator: VoxLockIsolator,
        onChunk: @Sendable (CapturedAudio) -> Void
    ) {
        let callStart = DispatchTime.now().uptimeNanoseconds
        MicChainDiag.noteQoS(stage: "echo")
        let total = chunks.reduce(0) { $0 + $1.samples.count }
        MicChainDiag.echoArrived(chunks: chunks.count, samples: total, waitMs: Double(callStart &- readyAt) / 1e6)
        if runLagGuard(now: callStart, isolator: isolator), !chunks.isEmpty,
           callStart &- readyAt > Self.guardStaleNanos {
            noteGuardDropped(chunks: chunks.count, samples: total)
            return
        }
        finishLagGuardPass(keptFreshChunks: !chunks.isEmpty, isolator: isolator)
        lock.lock()
        let sampleTap = voiceSampleTap
        let running = continuousRunning
        lock.unlock()
        guard running else { return }
        var out: [CapturedAudio] = []
        for chunk in chunks {
            sampleTap?(chunk.samples)
            MicChainDiag.record(.reference, samples: [Float](repeating: 0, count: chunk.samples.count))
            MicChainDiag.record(.afterCanceller, samples: chunk.samples)
            var voice = chunk.samples
            if guardStage == 0 {
                let began = DispatchTime.now().uptimeNanoseconds
                voice = isolator.process(chunk.samples, replyPlaying: sharedEngine.isOutputPlaying)
                let spent = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1e6
                MicChainDiag.voxLock(samples: chunk.samples.count, ms: spent)
                noteGuardVoxLock(ms: spent)
                let delay = Double(DispatchTime.now().uptimeNanoseconds &- readyAt) / 1e6
                IsolationClock.record(isolationMs: spent, addedDelayMs: delay)
            }
            out.append(CapturedAudio(samples: voice, sampleRate: chunk.sampleRate))
        }
        IsolationClock.noteCaptureDelay(ms: Double(DispatchTime.now().uptimeNanoseconds &- readyAt) / 1e6)
        for chunk in out {
            MicChainDiag.delivered(samples: chunk.samples.count)
            onChunk(chunk)
        }
    }

    /// Keeps the reference queue aligned with the mic for chunks the lag guard dropped.
    private static func skipReference(for chunks: [CapturedAudio], reference: EchoReferenceBus) {
        for chunk in chunks {
            let hops = chunk.samples.count / EchoReferenceAligner.hopSamples
            if hops > 0 { _ = reference.takeReferenceOrSilence(hops: hops, holdForLateReference: false) }
        }
    }

    private static func sumOfSquares(_ samples: [Float]) -> Double {
        var sum = 0.0
        for sample in samples { sum += Double(sample) * Double(sample) }
        return sum
    }

    private static func cancellerName(_ canceller: (any EchoCancelling)?, apple: Bool, isolated: Bool) -> String {
        guard !apple, let canceller else { return "apple" }
        guard let localVQE = canceller as? LocalVQEEchoCanceller else { return "\(type(of: canceller))" }
        switch localVQE.model {
        case .echoOnly: return isolated ? "localvqe-voxlock" : "localvqe"
        case .echoAndNoiseSuppression: return isolated ? "localvqe-joint+isolator" : "localvqe-joint"
        }
    }

    private static func isolationStatsLine(
        _ stats: VoxLockIsolator.Stats, delays: [Double], elapsed: Double
    ) -> String {
        let sorted = delays.sorted()
        let delayMean = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
        let delayP95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let framesPerRun = stats.runs == 0 ? 0 : Double(stats.frames) / Double(stats.runs)
        var line = String(
            format: "[canvas voice] voxlock state=%@ window=%.1fs chunks=%d isolated=%d "
                + "mean=%.1fms p95=%.1fms max=%.1fms per 256ms chunk rtf=%.2f "
                + "frames/run=%.1f runs=%d added-delay mean=%.0fms p95=%.0fms max=%.0fms "
                + "(tap to delivery, plus %.0fms algorithmic) removed=%.1fdB",
            stats.state.rawValue, elapsed, stats.chunks, stats.isolatedChunks,
            stats.meanMs, stats.p95Ms, stats.maxMs, stats.realTimeFactor,
            framesPerRun, stats.runs, delayMean, delayP95, sorted.last ?? 0,
            VoxLockIsolator.algorithmicDelayMs, stats.removedDB)
        if stats.state == .learning {
            line += " learned-frames=\(stats.learnedFrames)/\(VoiceSampleCollector.framesNeeded)"
        }
        if stats.state == .warming {
            line += String(format: " warm-up backlog=%.1fs", stats.backlogSeconds)
        }
        let chunkMs = Double(MicrophoneCapture.continuousChunkSamples) / 16
        if stats.realTimeFactor > 0.9 || stats.p95Ms > chunkMs * 0.9 || delayP95 > 1_000 {
            line += String(
                format: "\n[canvas voice] voxlock falling behind real time: rtf %.2f, p95 %.1fms per "
                    + "chunk against a %.0fms budget, p95 added delay %.0fms",
                stats.realTimeFactor, stats.p95Ms, chunkMs, delayP95)
        }
        return line
    }

    private func traceRawBuffer(_ buffer: AVAudioPCMBuffer) {
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        var squares = [Double](repeating: 0, count: channels)
        if let data = buffer.floatChannelData {
            let interleaved = buffer.format.isInterleaved
            for channel in 0..<channels {
                var sum = 0.0
                for frame in 0..<frames {
                    let sample = interleaved ? data[0][frame * channels + channel] : data[channel][frame]
                    sum += Double(sample) * Double(sample)
                }
                squares[channel] = sum
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if bufferTraceWindowStart == 0 { bufferTraceWindowStart = now }
        if bufferTraceChannelSquares.count != channels {
            bufferTraceChannelSquares = [Double](repeating: 0, count: channels)
        }
        bufferTraceCount += 1
        bufferTraceTotal += 1
        bufferTraceFrames += frames
        for channel in 0..<channels { bufferTraceChannelSquares[channel] += squares[channel] }
        let elapsed = Double(now - bufferTraceWindowStart) / 1_000_000_000
        var message: String?
        if elapsed >= Self.bufferTraceInterval {
            func dbfs(_ sum: Double, _ count: Int) -> String {
                guard count > 0, sum > 0 else { return "-inf" }
                return String(format: "%.1f", 10 * log10(sum / Double(count)))
            }
            let perChannel = bufferTraceChannelSquares.map { dbfs($0, bufferTraceFrames) }.joined(separator: ",")
            message = "tap buffers=\(bufferTraceCount) total=\(bufferTraceTotal) "
                + String(format: "window=%.1fs ", elapsed)
                + "format=\(Int(buffer.format.sampleRate))Hz/\(channels)ch"
                + (buffer.format.isInterleaved ? "/interleaved" : "")
                + " frames=\(bufferTraceFrames) rms_dbfs_by_channel=[\(perChannel)] "
                + "converted_rms_dbfs=\(dbfs(bufferTraceConvertedSquares, bufferTraceConvertedFrames))"
            bufferTraceCount = 0
            bufferTraceFrames = 0
            bufferTraceChannelSquares = [Double](repeating: 0, count: channels)
            bufferTraceConvertedSquares = 0
            bufferTraceConvertedFrames = 0
            bufferTraceWindowStart = now
        }
        lock.unlock()
        if let message { DispatchQueue.global(qos: .utility).async { Self.recordingLog(message) } }
    }

    private static func inputDeviceDescription(_ input: AVAudioInputNode) -> String {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var name = "unknown"
        var rate = 0.0
        if let unit = input.audioUnit,
           AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                &device, &size) == noErr {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cfName: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &nameSize, &cfName) == noErr,
               let value = cfName?.takeRetainedValue() as String? { name = value }
            address.mSelector = kAudioDevicePropertyNominalSampleRate
            var rateSize = UInt32(MemoryLayout<Float64>.size)
            _ = AudioObjectGetPropertyData(device, &address, 0, nil, &rateSize, &rate)
        }
        let hardware = input.inputFormat(forBus: 0)
        let output = input.outputFormat(forBus: 0)
        return "device=\"\(name)\" id=\(device) device_rate=\(Int(rate))Hz "
            + "hw_format=\(Int(hardware.sampleRate))Hz/\(hardware.channelCount)ch "
            + "node_format=\(Int(output.sampleRate))Hz/\(output.channelCount)ch"
    }

    private func logFormatMismatchOnce(buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        lock.lock()
        let shouldLog = !formatMismatchLogged
        formatMismatchLogged = true
        lock.unlock()
        guard shouldLog else { return }
        let message = "dropping audio after input-format mismatch buffer="
            + "\(Int(buffer.format.sampleRate))Hz/\(buffer.format.channelCount)ch converter="
            + "\(Int(converter.inputFormat.sampleRate))Hz/\(converter.inputFormat.channelCount)ch"
        DispatchQueue.global(qos: .utility).async { Self.recordingLog(message) }
    }

    private func logConversionFailureOnce(_ detail: String) {
        lock.lock()
        let shouldLog = !conversionFailureLogged
        conversionFailureLogged = true
        lock.unlock()
        guard shouldLog else { return }
        DispatchQueue.global(qos: .utility).async {
            Self.recordingLog("audio conversion produced no samples — \(detail)")
        }
    }

    func startCapture() throws {
        lock.lock()
        // A second `installTap` on bus 0 raises an uncatchable ObjC exception.
        guard !running, !continuousRunning else {
            lock.unlock()
            throw CaptureError.alreadyCapturing
        }
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
        let engine = currentEngine()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Self.targetSampleRate,
            channels: 1, interleaved: false
        ) else {
            throw CaptureError.converterUnavailable("could not build a 16 kHz mono format")
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CaptureError.converterUnavailable("no converter from \(inputFormat.sampleRate) Hz")
        }

        // Buffer size is a request, not a guarantee.
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.append(buffer, through: converter, to: targetFormat)
        }

        // A device change mid-hold changes the input format; the old converter would yield malformed audio.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.lock.lock()
            self?.formatChanged = true
            self?.lock.unlock()
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Wrapped: CoreAudio's message is an opaque code.
            input.removeTap(onBus: 0)
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        running = true
    }

    func stopCapture() throws -> CapturedAudio {
        // Remove the tap, stop the engine, then read the buffer, so no callback runs after the read.
        if running {
            currentEngine().inputNode.removeTap(onBus: 0)
            sharedEngine.stopUnlessPlaying()
            running = false
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }

        lock.lock()
        let captured = samples
        let changed = formatChanged
        samples.removeAll(keepingCapacity: false)
        formatChanged = false
        lock.unlock()

        // Fail loudly: a mangled transcript looks like the model mishearing.
        if changed { throw CaptureError.inputChangedMidCapture }

        return CapturedAudio(samples: captured, sampleRate: Self.targetSampleRate)
    }

    /// Failures drop the buffer: this is a realtime thread with nobody to throw to.
    private func append(_ buffer: AVAudioPCMBuffer, through converter: AVAudioConverter, to format: AVAudioFormat) {
        // Never feed the converter a buffer whose format does not match.
        guard buffer.format.sampleRate == converter.inputFormat.sampleRate,
              buffer.format.channelCount == converter.inputFormat.channelCount
        else {
            lock.lock(); formatChanged = true; lock.unlock()
            return
        }

        let ratio = format.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            // The converter asks repeatedly; the second ask reports end-of-stream so audio is not duplicated.
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let channel = out.floatChannelData?[0] else { return }

        let converted = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        lock.lock()
        samples.append(contentsOf: converted)
        lock.unlock()
    }
}

// MARK: - Transcription

/// The batch punctuated model (the streaming EOU model returns unpunctuated capitals). First run compiles for
/// 107–158 s, so `prepare()` runs at launch and reports progress through `onStatus`.
actor ParakeetTranscriber: SpeechTranscribing {

    enum TranscriptionError: LocalizedError {
        case notReady

        var errorDescription: String? {
            switch self {
            case .notReady: return "The speech model is still loading."
            }
        }
    }

    private let manager = AsrManager(config: .default)
    private var ready = false

    /// Read from settings: a no-argument `downloadAndLoad()` ignores the user's choice.
    private var version: AsrModelVersion = .v3
    private var customDirectory: URL?

    /// Called with human-readable progress while models load.
    private let onStatus: (@Sendable (String) -> Void)?

    init(onStatus: (@Sendable (String) -> Void)? = nil) {
        self.onStatus = onStatus
    }

    /// Marks the loaded model stale when the choice changed, so the next `prepare()` reloads.
    func use(_ settings: SpeechModelSettings) {
        let wanted: AsrModelVersion = settings.selectedID == "parakeet-v2" ? .v2 : .v3
        let folder = settings.customPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let changed = wanted != version || folder?.path != customDirectory?.path
        version = wanted
        customDirectory = folder
        if changed { ready = false }
    }

    /// Loads at most once. `ready` is re-checked after each await: actors are reentrant, and two concurrent compiles contend for the ANE.
    func prepare() async throws {
        if ready { return }

        onStatus?("Loading speech models…")
        let started = Date()

        let models = try await AsrModels.downloadAndLoad(to: customDirectory, version: version)
        if ready { return }

        try await manager.loadModels(models)
        if ready { return }

        ready = true
        onStatus?(String(format: "Speech models ready in %.1fs", Date().timeIntervalSince(started)))
    }

    func transcribe(_ audio: CapturedAudio) async throws -> String {
        let traceID = ModelTrace.start(component: "asr.batch.parakeet", input: ["sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "media_retention": "metadata_only"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            guard ready else { throw TranscriptionError.notReady }
            // Fresh per call: each push-to-talk press is independent and must not condition the next.
            var decoderState = try TdtDecoderState()
            let result = try await manager.transcribe(audio.samples, decoderState: &decoderState)
            let output = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            ModelTrace.event(traceID, stage: "output", data: ["text": output])
            return output
        } catch {
            traceError = error.localizedDescription
            throw error
        }
    }
}

/// The streaming EOU model in one-shot form: `process` always returns ""; the transcript comes from `finish()`.
actor EouTranscriber: SpeechTranscribing {

    enum TranscriptionError: LocalizedError {
        case notReady

        var errorDescription: String? {
            switch self {
            case .notReady: return "The speech model is still loading."
            }
        }
    }

    private let manager: StreamingEouAsrManager
    private var ready = false

    private var customDirectory: URL?

    private let onStatus: (@Sendable (String) -> Void)?

    init(chunkSize: StreamingChunkSize = .ms160, onStatus: (@Sendable (String) -> Void)? = nil) {
        manager = StreamingEouAsrManager(chunkSize: chunkSize)
        self.onStatus = onStatus
    }

    func useCustomDirectory(_ url: URL?) {
        if url?.path != customDirectory?.path { ready = false }
        customDirectory = url
    }

    /// Loads at most once; same reentrancy note as `ParakeetTranscriber.prepare()`.
    func prepare() async throws {
        if ready { return }

        onStatus?("Loading speech models…")
        let started = Date()

        if let customDirectory {
            try await manager.loadModels(from: customDirectory)
        } else {
            try await manager.loadModels()
        }
        if ready { return }

        ready = true
        onStatus?(String(format: "Speech models ready in %.1fs", Date().timeIntervalSince(started)))
    }

    /// `reset()` first: the manager accumulates tokens across calls, and presses are independent.
    func transcribe(_ audio: CapturedAudio) async throws -> String {
        let traceID = ModelTrace.start(component: "asr.batch.parakeet-eou", input: ["sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "media_retention": "metadata_only"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            guard ready else { throw TranscriptionError.notReady }
            await manager.reset()
            guard let buffer = ASRAudioBuffer.pcmBuffer(for: audio) else { return "" }
            _ = try await manager.process(audioBuffer: buffer)
            let text = try await manager.finish()
            let output = text.trimmingCharacters(in: .whitespacesAndNewlines)
            ModelTrace.event(traceID, stage: "output", data: ["text": output])
            return output
        } catch {
            traceError = error.localizedDescription
            throw error
        }
    }
}

actor NemotronTranscriber: SpeechTranscribing {
    enum TranscriptionError: LocalizedError {
        case notReady

        var errorDescription: String? {
            switch self {
            case .notReady: return "The speech model is still loading."
            }
        }
    }

    private let manager: StreamingNemotronMultilingualAsrManager
    private var ready = false
    private var customDirectory: URL?
    private let chunkSize: NemotronChunkSizeChoice
    private let language: NemotronLanguageChoice
    private let onStatus: (@Sendable (String) -> Void)?

    init(
        chunkSize: NemotronChunkSizeChoice = .ms2240,
        language: NemotronLanguageChoice = .automatic,
        placement: ASRPlacementChoice = .neuralEngine,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) {
        self.chunkSize = chunkSize
        self.language = language
        manager = StreamingNemotronMultilingualAsrManager(
            configuration: placement.mlConfiguration)
        self.onStatus = onStatus
    }

    func useCustomDirectory(_ url: URL?) {
        if url?.path != customDirectory?.path { ready = false }
        customDirectory = url
    }

    func prepare() async throws {
        if ready { return }

        onStatus?("Loading speech models…")
        let started = Date()
        let directory: URL
        if let customDirectory {
            directory = customDirectory
        } else {
            directory = try await SpeechModelManager.downloadStreamingNemotron(chunkSize: chunkSize, language: language)
        }
        try await manager.loadModels(from: directory)
        await manager.setLanguage(language.languageCode)
        await manager.setForcedPrefix(language.usesForcedPrefix)
        if ready { return }

        ready = true
        onStatus?(String(format: "Speech models ready in %.1fs", Date().timeIntervalSince(started)))
    }

    func transcribe(_ audio: CapturedAudio) async throws -> String {
        let traceID = ModelTrace.start(component: "asr.batch.nemotron", input: ["sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "media_retention": "metadata_only"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            guard ready else { throw TranscriptionError.notReady }
            await manager.reset()
            guard let buffer = ASRAudioBuffer.pcmBuffer(for: audio) else { return "" }
            _ = try await manager.process(audioBuffer: buffer)
            let text = try await manager.finish()
            await manager.reset()
            let output = text.trimmingCharacters(in: .whitespacesAndNewlines)
            ModelTrace.event(traceID, stage: "output", data: ["text": output])
            return output
        } catch {
            traceError = error.localizedDescription
            throw error
        }
    }
}

// MARK: - Streaming transcription

/// Safe only because the buffer is fully populated before construction, never touched again, and handed to one actor. Keep private.
private struct InferenceAudioBuffer: @unchecked Sendable {
    let value: AVAudioPCMBuffer
}

/// `process(audioBuffer:)` always returns ""; the transcript arrives through the callbacks set up in `start`.
/// `endpointSilenceMs` is an init parameter because `eouDebounceMs` is an actor property.
actor StreamingParakeet: SpeechStreaming {
    private let manager: StreamingEouAsrManager
    /// An unstructured task, so a consumer cancellation cannot reach a suspended CoreML prediction; `reset()` awaits it
    /// before clearing the manager so old inference never resumes into new-turn state.
    private var inFlightInference: (id: UUID, task: Task<Void, Error>)?
    /// A `Task`, not a `Bool`: assigned before any suspension, so a racing caller awaits the first load instead of starting its own.
    private var loadTask: Task<Void, Error>?

    init(chunkSize: StreamingChunkSize = .ms160, endpointSilenceMs: Int = 1280) {
        manager = StreamingEouAsrManager(chunkSize: chunkSize, eouDebounceMs: endpointSilenceMs)
    }

    /// A failed load clears `loadTask` so a transient error can be retried.
    private func ensureLoaded() async throws {
        if let loadTask { return try await loadTask.value }
        let task = Task { [manager] in
            let dir = try await SpeechModelManager.downloadStreamingEou()
            try await manager.loadModels(from: dir)
        }
        loadTask = task
        do {
            try await task.value
        } catch {
            loadTask = nil
            throw error
        }
    }

    func start(onEvent: @escaping @Sendable (SpeechStreamEvent) -> Void) async throws {
        let traceID = ModelTrace.start(component: "asr.streaming.parakeet.session", input: [:])
        do {
            try await ensureLoaded()
            await manager.setPartialCallback { text in
                ModelTrace.event(traceID, stage: "transcript.partial", data: ["text": text])
                onEvent(.partial(text))
            }
            await manager.setEouCallback { text in
                ModelTrace.event(traceID, stage: "transcript.final", data: ["text": text])
                onEvent(.endOfUtterance(text))
            }
            ModelTrace.event(traceID, stage: "ready", data: [:])
        } catch {
            ModelTrace.finish(traceID, error: error.localizedDescription)
            throw error
        }
    }

    func append(_ audio: CapturedAudio) async throws {
        let traceID = ModelTrace.start(component: "asr.streaming.parakeet.inference", input: ["sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "media_retention": "metadata_only"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        guard let buffer = Self.pcmBuffer(for: audio) else {
            traceError = "audio buffer unavailable"
            // Visible, not fatal: one bad frame must not end a live conversation.
            let report = "[canvas voice] StreamingParakeet.append: dropped "
                + "\(audio.samples.count) samples at \(audio.sampleRate) Hz — "
                + "could not build an AVAudioPCMBuffer\n"
            FileHandle.standardError.write(Data(report.utf8))
            return
        }
        // Also correct if reset/replay re-enters before the previous caller cleared its bookkeeping.
        if let previous = inFlightInference {
            do { try await previous.task.value } catch {
                traceError = error.localizedDescription
                throw error
            }
            clearInference(previous.id)
        }

        let id = UUID()
        let inferenceBuffer = InferenceAudioBuffer(value: buffer)
        let task = Task { [manager] in
            // Return value is always ""; `process`, not `appendAudio`, runs the encoder and fires the callbacks.
            _ = try await manager.process(audioBuffer: inferenceBuffer.value)
        }
        inFlightInference = (id, task)

        do {
            try await task.value
            clearInference(id)
        } catch {
            traceError = error.localizedDescription
            clearInference(id)
            throw error
        }
    }

    func reset() async {
        // Do not cancel: draining it keeps the cancellation out of the replay session.
        if let inference = inFlightInference {
            _ = try? await inference.task.value
            clearInference(inference.id)
        }
        await manager.reset()
    }

    private func clearInference(_ id: UUID) {
        guard inFlightInference?.id == id else { return }
        inFlightInference = nil
    }

    private static func pcmBuffer(for audio: CapturedAudio) -> AVAudioPCMBuffer? {
        guard !audio.samples.isEmpty,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: audio.sampleRate,
                channels: 1, interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(audio.samples.count)
        channel.update(from: audio.samples, count: audio.samples.count)
        return buffer
    }
}

// MARK: - Network

/// Checks the status so a 401 is not parsed as an unrecognised body.
struct URLSessionSender: VoiceStreaming {
    let session: URLSession = .shared

    /// Status is checked before any line: a non-2xx reply is one JSON error object, not SSE.
    func stream(_ httpRequest: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        let request = httpRequest.urlRequest
        return AsyncThrowingStream { continuation in
            let task = Task {
                let traceID = ModelTrace.request(component: "voice.http", request: request)
                do {
                    AppModel.trace("llm HTTP request \(Self.requestSummary(request))")
                    VoiceConnectionWarmer.shared.noteRequest(to: request.url)
                    defer { VoiceConnectionWarmer.shared.noteRequest(to: request.url) }
                    let (bytes, response) = try await BicycleAuthorization.bytes(for: request, session: session)
                    ModelTrace.event(traceID, stage: "response.headers", data: ["status": (response as? HTTPURLResponse)?.statusCode ?? 0])
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await byte in bytes { body.append(byte) }
                        ModelTrace.response(traceID, status: http.statusCode, body: body)
                        let snippet = String(decoding: body.prefix(2048), as: UTF8.self)
                        AppModel.trace("llm HTTP response endpoint=\(Self.endpoint(request.url)) status=\(http.statusCode) body_bytes=\(body.count)")
                        throw SendError.http(status: http.statusCode, body: snippet)
                    }
                    for try await line in bytes.lines {
                        ModelTrace.line(traceID, line)
                        continuation.yield(line)
                    }
                    ModelTrace.finish(traceID)
                    continuation.finish()
                } catch {
                    ModelTrace.finish(traceID, error: error.localizedDescription)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Never logs the prompt, messages, Authorization value or other secret content.
    private static func requestSummary(_ request: URLRequest) -> String {
        let body = (request.httpBody.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }) ?? [:]
        let model = body["model"] as? String ?? "(none)"
        let stream = body["stream"] as? Bool ?? false
        let limit: String
        if let value = body["max_tokens"] { limit = "max_tokens=\(value)" }
        else if let value = body["max_completion_tokens"] { limit = "max_completion_tokens=\(value)" }
        else { limit = "limit=none" }
        let effort = body["reasoning_effort"] as? String ?? "default"
        let tools = (body["tools"] as? [Any])?.count ?? 0
        let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let auth = authorization.hasPrefix("Bearer ") && authorization.count > "Bearer ".count
            ? "bearer-present" : "bearer-missing"
        return "endpoint=\(endpoint(request.url)) method=\(request.httpMethod ?? "GET") "
            + "model=\(model) stream=\(stream) \(limit) reasoning_effort=\(effort) tools=\(tools) "
            + "auth=\(auth) body_bytes=\(request.httpBody?.count ?? 0)"
    }

    private static func endpoint(_ url: URL?) -> String {
        guard let url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return "(missing)" }
        components.query = nil
        components.fragment = nil
        return components.url?.absoluteString ?? "(malformed)"
    }

    enum SendError: LocalizedError {
        case http(status: Int, body: String)

        var errorDescription: String? {
            guard case let .http(status, body) = self else { return nil }
            let hint: String
            switch status {
            case 401, 403: hint = "the API credential was rejected"
            case 429: hint = "rate limited"
            case 500...599: hint = "the provider had a server error"
            default: hint = "the request was refused"
            }
            let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = detail.count > 4 && detail.count < 400 ? " — \(detail)" : ""
            return "HTTP \(status): \(hint)\(tail)"
        }
    }
}

// MARK: - Dispatch

/// The session is captured at construction: a dispatch lands in the session selected when the user spoke.
struct SessionDispatchSink: VoiceDispatching {
    let session: AgentSession
    /// A fork of `session` whose answer returns to the conversation; every voice brief takes this lane.
    let lookUp: @MainActor @Sendable (AgentSession, ConfirmedBrief, LookupVerb) async throws -> VoiceDispatchDisposition
    /// The `Bool` is `quietTurn`: the model said nothing, so the app owes a sentence naming what it stopped.
    let cancelBackground: @MainActor @Sendable (AgentSession, String, Bool, UUID?) async throws -> Void
    let rerouteBackground: @MainActor @Sendable (
        AgentSession, UUID?, BackgroundRoutePreference, UUID?
    ) async throws -> Void
    let openBrowser: @MainActor @Sendable (AgentSession, String) async throws -> Void

    func dispatch(_ confirmed: ConfirmedBrief) async throws {
        _ = try await dispatchDisposition(confirmed)
    }

    func cancelBackgroundTask(named target: String) async throws {
        try await cancelBackground(session, target, false, nil)
    }

    func cancelBackgroundTask(named target: String, quietTurn: Bool) async throws {
        try await cancelBackground(session, target, quietTurn, nil)
    }

    func cancelBackgroundTask(named target: String, quietTurn: Bool,
                              operationID: UUID?) async throws {
        try await cancelBackground(session, target, quietTurn, operationID)
    }

    func rerouteBackgroundTask(task: UUID?, to route: BackgroundRoutePreference,
                               operationID: UUID?) async throws {
        try await rerouteBackground(session, task, route, operationID)
    }

    func openBrowserTab(site: String) async throws {
        try await openBrowser(session, site)
    }

    func dispatchDisposition(_ confirmed: ConfirmedBrief) async throws -> VoiceDispatchDisposition {
        let op = confirmed.operationID?.uuidString ?? "none"
        let verb: LookupVerb
        switch confirmed.kind {
        case .work:
            // Only a fallback: AppModel resolves the board's configured harness before spawning.
            verb = HarnessRegistry.current.defaultID
        case let .lookup(asked):
            verb = asked
        }
        Trace.line("session dispatch start op=\(op) kind=\(confirmed.kind) verb=\(verb.rawValue) "
                   + "reviewed=\(confirmed.reviewedDocument)")
        do {
            let disposition = try await lookUp(session, confirmed, verb)
            Trace.line("session dispatch done op=\(op) result=\(disposition)")
            return disposition
        } catch {
            Trace.line("session dispatch threw op=\(op) error=\(error.localizedDescription)")
            throw error
        }
    }
}

// MARK: - Confirmation classification

/// Its own narrow system prompt, not `VoiceRequest.build`: sending the dispatch tool into a classification call risks the model calling it.
struct LiveConfirmationClassifier: ConfirmationClassifying {
    enum ClassifyError: LocalizedError {
        case malformedResponse(String)

        var errorDescription: String? {
            switch self {
            case let .malformedResponse(detail): return "Malformed classifier response: \(detail)"
            }
        }
    }

    private let sender: any VoiceStreaming
    private let route: ClassifierRoute

    init(sender: any VoiceStreaming, route: ClassifierRoute) {
        self.sender = sender
        self.route = route
    }

    func classify(brief: String, reply: String) async throws -> ConfirmationDecision {
        let text = try await ClassifierCall.answer(
            instructions: Self.instructions,
            message: "Proposed brief: \(brief)\n\nReply: \(reply)",
            sender: sender, route: route, classifier: .confirmation
        )
        return try Self.decision(from: text)
    }

    // MARK: - The prompt

    /// The mechanism, not documentation: this turns "yes, but only X" into `amend`.
    private static let instructions = """
        You are classifying a reply to a pending confirmation in a hands-free \
        voice assistant. The assistant proposed a BRIEF describing work it \
        wants to do; the person replied. Decide what their reply means for \
        that brief.

        Do not pattern-match on individual words. A reply that opens with an \
        affirmation but goes on to narrow, qualify, or change the brief is an \
        AMEND, not a CONFIRM — someone being asked to confirm is exactly the \
        person who has just thought of a refinement, so amend is the likely \
        case, not the exception. Example: "yes — but only the empty-file \
        case, not the whole suite" is an amend whose revised brief keeps only \
        the empty-file case.

        AMEND is only for the SAME work. It changes HOW or WHAT of the brief \
        on the table: its scope, its target, or a constraint on it. A reply \
        that adds a DIFFERENT task is never an amend, however naturally it \
        follows — typically it starts "also", "and also", "one more thing", \
        or simply names another subject. Two cases, both unrelated: the \
        brief is "push this branch to the remote" and they say "also check \
        Reliance" — checking a stock is not a way of pushing a branch; the \
        brief is "book the 9am dentist appointment" and they say "one more \
        thing, what's the weather tomorrow" — the weather is not a property \
        of the appointment. Folding either into the brief dispatches work \
        nobody asked for under an answer nobody gave. And an amend is not a \
        yes: choose amend only when the reply also clearly agrees to go; \
        otherwise the amend is still waiting on an answer.

        Two replies are not answers at all.

        UNRELATED — they are talking about something else: a new request, or \
        a question about another subject. "Also send a codex agent at the \
        flaky upload test" and "what time does the pharmacy shut" are both \
        unrelated — one is about this machine and one is about an errand, and \
        neither says anything about the brief on the table. The question has \
        not been answered, so choose unrelated rather than bending the \
        sentence into an amend.

        UNCLEAR — the words came through broken and mean nothing either way: \
        "nose top", "ahead life", half a word, a fragment with no verb. Not a \
        decision, not a request. A bare fragment of a yes is unclear too, \
        never a confirm: "ahead", "a head", "goal doubt" are pieces of "go \
        ahead" with words dropped out of them, and a confirm given on one of \
        those starts work that cannot be taken back. Re-ask instead.

        A terse, sloppy or impatient answer is still an answer, NEVER \
        unrelated and never unclear: "go", "go ahead", "yes", "yeah", "do \
        it", "yeah fine whatever go on", "haan", "nope", "mm do it", "uh go \
        ahead" are confirms or cancels — a recognisable affirmative or \
        refusal stands however much filler surrounds it. Choose unrelated \
        only when the person is clearly on another subject, and unclear only \
        when you cannot make words out of it or all you have is a fragment \
        of a yes.

        Respond with ONLY one JSON object, no other text, in exactly one of \
        these shapes:
        {"decision": "confirm"}
        {"decision": "amend", "revised_brief": "<the brief, rewritten to match what they actually want>"}
        {"decision": "cancel"}
        {"decision": "unrelated"}
        {"decision": "unclear"}
        """

    // MARK: - The decision

    /// Takes the first `{...}` span; anything that does not decode throws rather than defaulting to `cancel`.
    private static func decision(from text: String) throws -> ConfirmationDecision {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end else {
            throw ClassifyError.malformedResponse("no JSON object in response: \(text)")
        }
        let jsonSlice = text[start...end]
        guard let data = jsonSlice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decision = object["decision"] as? String
        else {
            throw ClassifyError.malformedResponse("unparseable JSON: \(jsonSlice)")
        }

        switch decision {
        case "confirm":
            return .confirm
        case "amend":
            guard let revisedBrief = (object["revised_brief"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !revisedBrief.isEmpty
            else {
                throw ClassifyError.malformedResponse("amend with no usable revised_brief: \(jsonSlice)")
            }
            return .amend(brief: revisedBrief)
        case "cancel":
            return .cancel
        case "unrelated":
            return .unrelated
        case "unclear":
            return .unclear
        default:
            throw ClassifyError.malformedResponse("unrecognised decision \(decision)")
        }
    }
}

// MARK: - Answering a permission question by voice

/// The rule lives in `CanvasCore` (`PermissionAnswer.classifierInstructions`) so tests can pin it.
struct LivePermissionClassifier: PermissionClassifying {
    enum ClassifyError: LocalizedError {
        case unrecognisedAnswer(String)

        var errorDescription: String? {
            switch self {
            case let .unrecognisedAnswer(text):
                return "The reply could not be read as an answer: \(text)"
            }
        }
    }

    private let sender: any VoiceStreaming
    private let route: ClassifierRoute

    init(sender: any VoiceStreaming, route: ClassifierRoute) {
        self.sender = sender
        self.route = route
    }

    func classify(question: String, reply: String) async throws -> PermissionReplyReading {
        let text = try await ClassifierCall.answer(
            instructions: PermissionAnswer.classifierInstructions,
            message: "Question: \(question)\n\nReply: \(reply)",
            sender: sender, route: route, classifier: .permission
        )
        return try Self.reading(from: text)
    }

    /// An unreadable answer throws, so the question goes to the board instead of defaulting to `deny`.
    private static func reading(from text: String) throws -> PermissionReplyReading {
        let cleaned = text
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: ".", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = cleaned.split(separator: "\n").map({
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }).last(where: { !$0.isEmpty })?.lowercased() else {
            throw ClassifyError.unrecognisedAnswer(text)
        }
        // Not-an-answer readings first: "unclear — they may have meant allow" must not read as allow.
        if line.contains("unrelated") { return .unrelated }
        if line.contains("unclear") { return .unclear }
        if line.contains("conditional") { return .conditional }
        // `allow_all` before `allow`, which it contains.
        if line.contains("allow_all") || line.contains("allow all") { return .answer(.allowAll) }
        if line.contains("deny") { return .answer(.deny) }
        if line.contains("allow") { return .answer(.allow) }
        throw ClassifyError.unrecognisedAnswer(line)
    }
}

// MARK: - The explain-it-back check

/// The rule lives in `CanvasCore` (`ComprehensionCheck.triggerInstructions`). A nil route throws, which the gate treats as no check.
/// No check opens on a board being replayed: nobody is there to answer.
struct ReplaySilencedComprehensionTrigger: ComprehensionTriggering {
    let base: any ComprehensionTriggering
    let boardID: UUID?

    func check(brief: String, evidence: String,
               prior: ComprehensionCheck.Prior?) async throws -> ComprehensionTrigger {
        if ChatReplayBoards.shared.isReplaying(boardID) {
            AppModel.trace("comprehension gap=none: chat replay board, no check")
            return .none
        }
        return try await base.check(brief: brief, evidence: evidence, prior: prior)
    }
}

struct LiveComprehensionTrigger: ComprehensionTriggering {
    enum ClassifyError: LocalizedError {
        case malformedResponse(String)

        var errorDescription: String? {
            switch self {
            case let .malformedResponse(detail): return "Malformed comprehension trigger response: \(detail)"
            }
        }
    }

    private let sender: any VoiceStreaming
    private let route: ClassifierRoute?

    init(sender: any VoiceStreaming, route: ClassifierRoute?) {
        self.sender = sender
        self.route = route
    }

    func check(brief: String, evidence: String,
               prior: ComprehensionCheck.Prior?) async throws -> ComprehensionTrigger {
        let text = try await ClassifierCall.answer(
            instructions: ComprehensionCheck.triggerInstructions,
            message: ComprehensionCheck.triggerMessage(brief: brief, evidence: evidence, prior: prior),
            sender: sender, route: route, classifier: .comprehensionTrigger
        )
        return try Self.trigger(from: text)
    }

    /// Unparseable answers throw rather than defaulting silently to `.none`.
    private static func trigger(from text: String) throws -> ComprehensionTrigger {
        // An empty reply is the route failing, not a trigger of `none`; it throws and the dispatch still goes out.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ClassifyError.malformedResponse("the trigger returned an empty reply")
        }

        guard let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}"), start <= end else {
            throw ClassifyError.malformedResponse("no JSON object in response: \(trimmed)")
        }
        let jsonSlice = trimmed[start...end]
        guard let data = jsonSlice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["trigger"] as? String
        else {
            throw ClassifyError.malformedResponse("unparseable JSON: \(jsonSlice)")
        }

        if name == "none" { return .none }
        guard let gap = ComprehensionGap(rawValue: name) else {
            throw ClassifyError.malformedResponse("unrecognised trigger \(name)")
        }
        let questions = ((object["questions"] as? [Any]) ?? [])
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // A gap with no question is no check, not an error: never hold work behind a question that does not exist.
        return .check(gap: gap, questions: Array(questions.prefix(ComprehensionCheck.maximumQuestions)))
    }
}

/// The rubric is `ComprehensionCheck.graderInstructions` in `CanvasCore`.
struct LiveComprehensionGrader: ComprehensionGrading {
    enum ClassifyError: LocalizedError {
        case malformedResponse(String)

        var errorDescription: String? {
            switch self {
            case let .malformedResponse(detail): return "Malformed comprehension grade: \(detail)"
            }
        }
    }

    private let sender: any VoiceStreaming
    private let route: ClassifierRoute?

    init(sender: any VoiceStreaming, route: ClassifierRoute?) {
        self.sender = sender
        self.route = route
    }

    func grade(brief: String, question: String, evidence: String,
               reply: String) async throws -> ComprehensionGrade {
        let text = try await ClassifierCall.answer(
            instructions: ComprehensionCheck.graderInstructions,
            message: """
                Brief: \(brief)

                Question: \(question)

                Evidence:
                \(evidence)

                Reply: \(reply)
                """,
            sender: sender, route: route, classifier: .comprehensionGrader
        )
        return try Self.grade(from: text)
    }

    /// An unreadable grade throws, which the gate turns into a spoken hold, never a silent pass.
    private static func grade(from text: String) throws -> ComprehensionGrade {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end else {
            throw ClassifyError.malformedResponse("no JSON object in response: \(text)")
        }
        let jsonSlice = text[start...end]
        guard let data = jsonSlice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["grade"] as? String
        else {
            throw ClassifyError.malformedResponse("unparseable JSON: \(jsonSlice)")
        }

        switch name {
        case "passed":
            return .passed
        case "disputed":
            return .disputed
        case "failed":
            let missing = (object["missing"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failed(missing: missing.isEmpty ? "everything the change actually does" : missing)
        default:
            throw ClassifyError.malformedResponse("unrecognised grade \(name)")
        }
    }
}

// MARK: - Parallel voice routing

/// `CoreTurnRouter` over the Mac's System One client and classifier transport.
enum LiveVoiceTurnRouter {
    /// - Parameter thresholds: unused by the router; Decide reads them through `jevThresholds`.
    static func make(systemOne: @escaping @Sendable () -> JevEndpoint?,
                     sender: any VoiceStreaming, fallbackRoute: ClassifierRoute,
                     thresholds: @escaping @Sendable () -> JevThresholds = { .shipped },
                     logsCalls: @escaping @Sendable () -> Bool = { false },
                     boardContext: (@Sendable () -> BoardContext?)? = nil,
                     onFilesInPlay: (@Sendable ([VoiceTurnRoutingInput.FileInPlay]) -> Void)? = nil) -> CoreTurnRouter {
        let callLog: @Sendable () -> (@Sendable (String) -> Void)? = {
            guard logsCalls() else { return nil }
            return { line in AppModel.trace(line) }
        }
        let jev = SystemOneClient(endpoint: systemOne, trace: { AppModel.trace($0) }, callLog: callLog)
        return CoreTurnRouter(
            jev: jev,
            classify: { instructions, message in
                try await ClassifierCall.answer(instructions: instructions, message: message, sender: sender,
                                                route: fallbackRoute, classifier: .turnRouter)
            },
            boardContext: boardContext, onFilesInPlay: onFilesInPlay,
            trace: { AppModel.trace($0) })
    }
}

extension SystemOneClient: JevAsking {
    public func decideAnswer<T: Sendable>(kind: String, operationID: UUID?, state: [String: Any],
                                          questions: [String: Any], timeout: TimeInterval,
                                          decode: @Sendable ([String: Any]) throws -> T,
                                          fallback: @Sendable () async throws -> T) async throws -> (value: T, fromJev: Bool) {
        let (value, source) = try await decide(kind: kind, operationID: operationID, state: state,
                                               questions: questions, timeout: timeout, decode: decode,
                                               fallback: fallback)
        return (value, source == .jev)
    }

    public func isCancellation(_ error: any Error) -> Bool {
        SystemOneClient.isCancellation(error)
    }
}

// MARK: - Shared classifier transport

/// One narrow, tool-free model call. Every failure is traced by name before it is thrown, because some fallbacks look like a check that ran.
private enum ClassifierCall {
    enum Failure: LocalizedError {
        case provider(message: String)
        case noRoute(ClassifierRoute.Lane)

        var errorDescription: String? {
            switch self {
            case let .provider(message): return message
            case let .noRoute(lane): return "no \(lane.rawValue) route was resolved when the pipeline was built"
            }
        }
    }

    static func answer(
        instructions: String,
        message: String,
        sender: any VoiceStreaming,
        route: ClassifierRoute?,
        classifier: ClassifierRoute.Classifier
    ) async throws -> String {
        try await text(
            instructions: instructions, message: message, sender: sender, route: route,
            name: classifier.rawValue, lane: classifier.lane,
            component: "classifier.\(classifier.rawValue)", purpose: "classifier",
            fallbackFrom: classifier == .turnRouter ? "jev" : nil)
    }

    static func text(
        instructions: String,
        message: String,
        sender: any VoiceStreaming,
        route: ClassifierRoute?,
        name: String,
        lane: ClassifierRoute.Lane,
        component: String,
        purpose: String,
        fallbackFrom: String? = nil,
        maxTokens: Int? = nil,
        temperature: Double? = nil
    ) async throws -> String {
        try await textAndStop(instructions: instructions, message: message, sender: sender, route: route,
                              name: name, lane: lane, component: component, purpose: purpose,
                              fallbackFrom: fallbackFrom, maxTokens: maxTokens, temperature: temperature).text
    }

    /// Also returns the stream's stop reason (`length` at the output limit), or nil.
    static func textAndStop(
        instructions: String,
        message: String,
        sender: any VoiceStreaming,
        route: ClassifierRoute?,
        name: String,
        lane: ClassifierRoute.Lane,
        component: String,
        purpose: String,
        fallbackFrom: String? = nil,
        maxTokens: Int? = nil,
        temperature: Double? = nil
    ) async throws -> (text: String, stop: String?) {
        let traceID = ModelTrace.start(component: component, input: ["instructions": instructions, "message": message, "route": route.map(\.description) ?? "unconfigured"])
        do {
            guard let route else { throw Failure.noRoute(lane) }
            let request = try route.request(instructions: instructions, message: message,
                                            maxTokens: maxTokens, temperature: temperature,
                                            purpose: purpose)
            var text = ""
            var stop: String?
            let lines = ModelTrace.$purpose.withValue(purpose) {
                ModelTrace.$route.withValue("\(name)/lane=\(route.lane.rawValue)/\(route.credential.kind.rawValue)") {
                    ModelTrace.$fallbackFrom.withValue(fallbackFrom) {
                        sender.stream(HTTPRequest(request))
                    }
                }
            }
            for try await delta in VoiceStream.events(from: lines, wireFormat: route.credential.wireFormat) {
                switch delta {
                case let .text(chunk):
                    text += chunk
                case let .providerError(message):
                    throw Failure.provider(message: message)
                case let .finished(stopReason):
                    stop = stopReason
                case .toolCall, .toolCallStarted, .textBlockEnded, .unknown, .usage:
                    continue // no tool is offered on this call; nothing to reassemble
                }
            }
            ModelTrace.event(traceID, stage: "output", data: ["text": text, "stop": stop ?? "none"])
            ModelTrace.finish(traceID)
            return (text, stop)
        } catch {
            ModelTrace.finish(traceID, error: error.localizedDescription)
            let target = route.map(\.description) ?? "lane=\(lane.rawValue) no route"
            AppModel.trace("\(purpose) \(name) failed \(target) — \(error.localizedDescription)")
            throw error
        }
    }
}

enum LiveBlockEditComposer {
    static func make(sender: any VoiceStreaming, route: ClassifierRoute) -> BlockEditComposer {
        BlockEditComposer(trace: { AppModel.trace($0) }) { instructions, message in
            try await ClassifierCall.text(
                instructions: instructions, message: message, sender: sender, route: route,
                name: "blockEdit", lane: .voice,
                component: "document.edit", purpose: "edit",
                maxTokens: 800, temperature: 0)
        }
    }
}

enum LiveDocumentDrafter {
    static func make(sender: any VoiceStreaming, route: ClassifierRoute) -> DocumentDrafter {
        DocumentDrafter { instructions, message in
            try await ClassifierCall.text(
                instructions: instructions, message: message, sender: sender, route: route,
                name: "documentDraft", lane: .voice,
                component: "document.draft", purpose: "draft",
                maxTokens: 600)
        }
    }
}

enum LiveGuideLineComposer {
    static func make(sender: any VoiceStreaming, route: ClassifierRoute) -> GuideLineComposer.Compose {
        { instructions, message in
            try await ClassifierCall.text(
                instructions: instructions, message: message, sender: sender, route: route,
                name: "guideLine", lane: .voice,
                component: "guide.line", purpose: "guide_line",
                maxTokens: 160)
        }
    }
}

enum LiveNotepadKeeper {
    static func make(sender: any VoiceStreaming, route: ClassifierRoute) -> NotepadKeeper {
        NotepadKeeper(trace: { AppModel.trace($0) }) { instructions, message in
            try await ClassifierCall.text(
                instructions: instructions, message: message, sender: sender, route: route,
                name: "notepadKeeper", lane: .voice,
                component: "document.notepad", purpose: "notepad",
                maxTokens: NotepadKeeper.maxOutputTokens, temperature: 0)
        }
    }
}

enum LiveChangeMapNarrator {
    static func make(sender: any VoiceStreaming, route: ClassifierRoute) -> ChangeMapNarrator {
        ChangeMapNarrator(trace: { AppModel.trace($0) }) { instructions, message in
            try await ClassifierCall.text(
                instructions: instructions, message: message, sender: sender, route: route,
                name: "changeMapNotes", lane: .voice,
                component: "change_map.notes", purpose: "change_map_notes",
                maxTokens: ChangeMapNarrator.maxOutputTokens, temperature: 0)
        }
    }
}

/// Resolved from settings alone, so it works with the microphone off; a voice route needing a running tool falls back to the authoring route.
enum LivePastePlanCall {
    static func voiceLane(_ tuning: VoiceTuningSettings, repoPath: String?) async
        -> (credential: VoiceCredential, sender: any VoiceStreaming)? {
        if tuning.usesBicycleVoice { return (FastMode.credential, URLSessionSender()) }
        switch tuning.modelChoice {
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            guard await ChatGPTVoiceAccount.shared.isConnected() else { return nil }
            return (VoiceCredential(kind: .chatGPTSubscription, token: ""), ChatGPTAuthorizedSender())
        case .claudeHaiku, .gpt41MiniAPI:
            return VoiceCredential.resolve(for: tuning.modelChoice, repoPath: repoPath ?? "").map { ($0, URLSessionSender()) }
        default:
            return nil
        }
    }

    static func make(tuning: VoiceTuningSettings = AppSettings.current, repoPath: String? = nil) async
        -> PastePlanFiller.ModelCall? {
        var route: ClassifierRoute?
        var sender: any VoiceStreaming = URLSessionSender()
        var lane = "voice"
        if let voice = await voiceLane(tuning, repoPath: repoPath),
           let voiceRoute = try? ClassifierRoute.voice(settings: tuning, credential: voice.credential) {
            route = voiceRoute
            sender = voice.sender
        } else if let credential = AppRoutes.authoringCredential(tuning: tuning),
                  let authoring = try? ClassifierRoute.authoring(settings: tuning, credential: credential) {
            route = authoring
            sender = credential.kind == .chatGPTSubscription ? ChatGPTAuthorizedSender() : URLSessionSender()
            lane = "authoring"
        }
        guard let route else {
            AppModel.trace("presentation-skills: paste plan has no route lane=none")
            return nil
        }
        AppModel.trace("presentation-skills: paste plan route lane=\(lane) \(route)")
        let callSender = sender
        let callLane: ClassifierRoute.Lane = lane == "voice" ? .voice : .authoring
        return { instructions, message in
            let reply = try await ClassifierCall.textAndStop(
                instructions: instructions, message: message, sender: callSender, route: route,
                name: "pastePlan", lane: callLane,
                component: "presentation_skills.paste_plan", purpose: "paste_plan",
                maxTokens: PastePlanFiller.maxOutputTokens, temperature: 0)
            // A reply cut at the limit is not JSON; the filler retries with a note to be brief.
            if PastePlanFiller.CutOff.isCutOff(reply.stop) {
                throw PastePlanFiller.CutOff(reason: reply.stop ?? "length", partial: reply.text)
            }
            return reply.text
        }
    }
}

enum LiveWorkflowCompiler {
    static func make(sender: any VoiceStreaming, route: ClassifierRoute) -> WorkflowCompiler {
        WorkflowCompiler(trace: { AppModel.trace($0) }) { instructions, message in
            try await ClassifierCall.text(
                instructions: instructions, message: message, sender: sender, route: route,
                name: "workflowCompile", lane: .voice,
                component: "workflow.compile", purpose: "workflow_compile",
                maxTokens: WorkflowCompiler.maxOutputTokens, temperature: 0)
        }
    }
}

// MARK: - Speech synthesis

/// Never calls `stopSpeaking()` on entry: that made consecutive sentences cancel each other. Only `cancelCurrent()` stops.
final class SystemUtterancePlayer: NSObject, UtterancePlaying, @unchecked Sendable {

    private let playbackLock = NSLock()
    private var playbackDuration = AudiblePlaybackDuration()
    private var playbackUtterance: ObjectIdentifier?

    private static var playbackNow: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    var playedReplySeconds: Double {
        playbackLock.withLock { playbackDuration.seconds(at: Self.playbackNow) }
    }
    func resetReplyPlayback() {
        playbackLock.withLock { playbackDuration = AudiblePlaybackDuration(); playbackUtterance = nil }
    }
    private func playbackStarted(_ utterance: AVSpeechUtterance) {
        playbackLock.withLock {
            playbackUtterance = ObjectIdentifier(utterance)
            playbackDuration.start(at: Self.playbackNow)
        }
    }
    private func playbackEnded(_ utterance: AVSpeechUtterance) {
        playbackLock.withLock {
            guard playbackUtterance == ObjectIdentifier(utterance) else { return }
            playbackDuration.stop(at: Self.playbackNow)
            playbackUtterance = nil
        }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Never>?
    /// No lock: `SpeechQueue` keeps at most one `play` live.
    private var onStart: (@Sendable () -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        let traceID = ModelTrace.start(component: "tts.system", input: ["text": chunk.text, "rate": 0.55])
        defer { ModelTrace.finish(traceID) }
        let utterance = AVSpeechUtterance(string: chunk.text)
        // Measured: default reads ~102 wpm; 0.55 is ~145 wpm; 0.58 sounds hurried.
        utterance.rate = 0.55
        let spokeAt = SpeechTrace.now()
        self.onStart = { [chunk] in
            SpeechTrace.emit(String(
                format: "SYSTEM VOICE started after %.1fms chars=%d engine=AVSpeechSynthesizer",
                SpeechTrace.since(spokeAt), chunk.text.count))
            onStart()
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            SpeechStart.mark(.sent, route: "system")
            synthesizer.speak(utterance)
        }
        ModelTrace.event(traceID, stage: "playback.returned", data: ["pcm_available": false, "reason": "system_speech_api"])
        SpeechTrace.emit(String(
            format: "SYSTEM VOICE finished after %.1fms", SpeechTrace.since(spokeAt)))
    }

    func cancelCurrent() async {
        if synthesizer.isSpeaking {
            SpeechTrace.emit("SYSTEM VOICE cancelled mid-utterance reason=interrupt")
            synthesizer.stopSpeaking(at: .immediate)
        }
        resume()
    }

    /// At most once: `didFinish` and `didCancel` can both arrive, and resuming twice traps.
    private func resume() {
        continuation?.resume()
        continuation = nil
    }
}

extension SystemUtterancePlayer: AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        playbackStarted(utterance)
        SpeechStart.mark(.bytes)
        let handler = onStart
        onStart = nil
        handler?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        playbackEnded(utterance)
        resume()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        playbackEnded(utterance)
        resume()
    }
}

/// `MLModel(contentsOf:)` can abort the process while compiling a Metal graph; a durable marker lets the next launch
/// clear only Apple's derived graph cache (`com.apple.e5rt.e5bundlecache`). The downloaded weights are never touched.
private enum PocketTtsCoreMLRecovery {
    private static let lock = NSLock()
    private static let markerURL = SupportDirectories.supportDirectory
        .appendingPathComponent("pockettts-coreml-load.marker")
    /// Runs once to discard cache entries from older builds; good graphs stay warm after that.
    private static let cacheResetVersionURL = SupportDirectories.supportDirectory
        .appendingPathComponent("pockettts-coreml-cache-reset-v1")
    /// Apple's cache is named after the bundle identifier, so this is the folder `LaunchGuard` guards.
    private static let runtimeCacheURL = LaunchGuard.defaultCachesDirectory()!
        .appendingPathComponent(LaunchGuard.cacheDirectoryName, isDirectory: true)

    static func beginModelLoad() -> UUID {
        lock.lock()
        defer { lock.unlock() }

        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: cacheResetVersionURL.path) {
            clearRuntimeCache()
            try? fileManager.createDirectory(
                at: SupportDirectories.supportDirectory,
                withIntermediateDirectories: true
            )
            try? Data("1\n".utf8).write(to: cacheResetVersionURL, options: .atomic)
        }
        let hadInterruptedLoad = fileManager.fileExists(atPath: markerURL.path)
        if hadInterruptedLoad {
            clearRuntimeCache()
        }

        let attempt = UUID()
        do {
            try fileManager.createDirectory(
                at: SupportDirectories.supportDirectory,
                withIntermediateDirectories: true
            )
            try attempt.uuidString.data(using: .utf8)!.write(to: markerURL, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data(
                "[canvas voice] could not record PocketTTS Core ML load state — \(error.localizedDescription)\n".utf8
            ))
        }
        return attempt
    }

    static func finishModelLoad(_ attempt: UUID) {
        lock.lock()
        defer { lock.unlock() }

        guard (try? String(contentsOf: markerURL, encoding: .utf8)) == attempt.uuidString else {
            return
        }
        try? FileManager.default.removeItem(at: markerURL)
    }

    private static func clearRuntimeCache() {
        guard FileManager.default.fileExists(atPath: runtimeCacheURL.path) else {
            FileHandle.standardError.write(Data(
                "[canvas voice] recovering interrupted PocketTTS load; Core ML runtime cache was already absent\n".utf8
            ))
            return
        }
        do {
            try FileManager.default.removeItem(at: runtimeCacheURL)
            FileHandle.standardError.write(Data(
                "[canvas voice] recovering interrupted PocketTTS load; cleared derived Core ML runtime cache\n".utf8
            ))
        } catch {
            FileHandle.standardError.write(Data(
                "[canvas voice] could not clear Core ML runtime cache — \(error.localizedDescription)\n".utf8
            ))
        }
    }
}

final class PocketTtsUtterancePlayer: NSObject, AvailabilityReportingPlayer, ReplyStreamingUtterancePlaying, @unchecked Sendable {

    /// Placement and voice are read at construction; `updateVoice(_:)` replaces this manager for the next reply.
    private var manager = PocketTtsManager(
        defaultVoice: PocketTTSVoice.resolve(AppSettings.current.ttsVoice),
        placement: AppSettings.current.ttsPlacement.fluidPlacement)
    /// Selecting the already-active voice is a no-op rather than discarding a warm model.
    private var selectedVoice = PocketTTSVoice.resolve(AppSettings.current.ttsVoice)
    /// An older load finishing after a voice change must not mark the replacement ready.
    private var configurationGeneration = 0
    /// Its own lock, so neither `framePlayedBack` nor routing touches `lock`.
    let contention = SpeechContentionMonitor()
    private let lock = NSLock()
    private var warmUpTask: Task<Void, Never>?
    private var ready = false
    private var currentPlayer: AVAudioPlayer?
    private var continuation: CheckedContinuation<Void, Never>?
    private var activeSession: PocketTtsSession?
    private var frameTask: Task<Void, Never>?
    /// `PocketTtsSession.cancel()` can take seconds and must not block the barge-in reset; the next reply awaits it so two sessions never contend for CoreML.
    private var pendingSessionCancellation: Task<Void, Never>?
    /// One node per engine, guarded by `lock`.
    private var framePlayer = AVAudioPlayerNode()
    /// Read at each use: the microphone can replace the engine between replies.
    private let sharedEngine: SharedAudioEngine
    private var frameEngine: AVAudioEngine { sharedEngine.engine }

    init(sharedEngine: SharedAudioEngine = SharedAudioEngine()) {
        self.sharedEngine = sharedEngine
        super.init()
    }
    /// Independent of `lock`: the render tap must never queue behind session bookkeeping.
    private let echoReferenceLock = NSLock()
    private var echoReference: EchoReferenceBus?
    private var echoReferenceTapInstalled = false
    /// Open only from `play()` to the final `.dataPlayedBack`: idle render zeroes are not a far-end signal.
    private var renderedEchoReferenceEnabled = false

    func useEchoReference(_ reference: EchoReferenceBus?) {
        echoReferenceLock.lock()
        echoReference = reference
        echoReferenceLock.unlock()
    }

    private func echoReferenceSnapshot() -> EchoReferenceBus? {
        echoReferenceLock.lock()
        defer { echoReferenceLock.unlock() }
        return echoReference
    }

    private func setRenderedEchoReferenceEnabled(_ enabled: Bool) {
        echoReferenceLock.lock()
        renderedEchoReferenceEnabled = enabled
        echoReferenceLock.unlock()
    }
    private let frameFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false
    )!
    /// Six 80 ms frames cover the CoreML decoder's idle-machine stalls (365–407 ms). Under load gaps reach 1.5 s, but more
    /// runway only delays every first word; `CANVAS_TTS_RUNWAY` overrides it for measurement.
    private static let initialFrameRunway: Int = {
        guard let raw = ProcessInfo.processInfo.environment["CANVAS_TTS_RUNWAY"],
              let frames = Int(raw), frames >= 1
        else { return 6 }
        return frames
    }()
    private var pendingInitialFrames: [(buffer: AVAudioPCMBuffer, ordinal: Int?)] = []
    private var didStartSessionPlayback = false
    /// Maps each frame to its enqueued text (`AudioFrame.utteranceIndex`) for one report per text.
    private var utterances = UtteranceLedger()
    private var utteranceReports: [Int: @Sendable (UtterancePlayback) -> Void] = [:]
    /// Fired when the ledger sees a text's first frame played; called outside the lock.
    private var utteranceStarts: [Int: @Sendable () -> Void] = [:]
    /// Reports run the queue's closure, which must not run under a lock the audio callbacks take. Every unlock site drains it.
    private var undeliveredReports: [(UtterancePlayback, (@Sendable (UtterancePlayback) -> Void)?)] = []
    private var sessionOnStart: (@Sendable () -> Void)?
    /// Buffers scheduled but not yet played: the real reply tail, which keeps barge-in armed.
    private var scheduledSessionFrames = 0
    /// Input closed, not PCM finished: a fast LLM can close input before the first frame.
    private var sessionInputFinished = false
    private var sessionFrameStreamFinished = false
    private var sessionOnPlaybackFinished: (@Sendable () -> Void)?
    private var onGeneratedFrame: (@Sendable (Int) -> Void)?
    private var onPlaybackStarted: (@Sendable () -> Void)?
    private var onPlayedFrame: (@Sendable () -> Void)?
    // MARK: Instrumentation
    // Underrun: `scheduledSessionFrames` reaches zero while FluidAudio still produces PCM. Logged once per underrun,
    // one running line per `traceReportEvery` frames, one summary per reply. All read and written under `lock`.
    private static let traceReportEvery = 25
    private var traceFramesGenerated = 0
    var playedReplySeconds: Double? {
        lock.lock(); defer { lock.unlock() }
        return activeSession == nil ? nil : Double(traceFramesPlayed) * 0.08
    }
    private var traceFramesPlayed = 0
    private var traceAudioSeconds = 0.0
    private var traceLastGeneratedAt: Double?
    private var traceMaxGenerationGap = 0.0
    private var traceLateGenerations = 0
    private var traceUnderruns = 0
    private var traceUnderrunSince: Double?
    private var traceStarvedMilliseconds = 0.0
    private var traceSessionOpenedAt = 0.0
    private var tracePlaybackStartedAt: Double?
    private var traceLastReportedFrame = 0
    private var tracePeakQueueDepth = 0

    /// Render drift (node sample clock vs wall clock) separates a CPU-starved render path from a data-starved node.
    private static func priorityName(_ priority: TaskPriority) -> String {
        switch priority {
        case .high: return "high/userInitiated"
        case .medium: return "medium/default"
        case .low: return "low/utility"
        case .background: return "background"
        default: return "unknown"
        }
    }

    private func renderedSecondsLocked() -> Double? {
        guard let nodeTime = framePlayer.lastRenderTime,
              let playerTime = framePlayer.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0
        else { return nil }
        return Double(playerTime.sampleTime) / playerTime.sampleRate
    }

    private func renderDriftLocked() -> String {
        guard let rendered = renderedSecondsLocked(), let startedAt = tracePlaybackStartedAt
        else { return "n/a" }
        let wall = SpeechTrace.since(startedAt) / 1000
        return String(format: "%.0fms", (wall - rendered) * 1000)
    }

    private var lastError: String?

    var isReady: Bool {
        get async { readReady() }
    }

    var loadFailure: String? {
        lock.lock(); defer { lock.unlock() }
        return lastError
    }

    /// Sync helper: `NSLock` is unavailable directly inside an async body under Swift 6.
    private func readReady() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ready
    }

    /// The reply already speaking keeps its voice; the new manager serves the next reply.
    func updateVoice(_ storedVoice: String) {
        let voice = PocketTTSVoice.resolve(storedVoice)
        let placement = AppSettings.current.ttsPlacement.fluidPlacement

        lock.lock()
        guard voice != selectedVoice else { lock.unlock(); return }
        selectedVoice = voice
        configurationGeneration &+= 1
        manager = PocketTtsManager(defaultVoice: voice, placement: placement)
        // Generation checks keep the old warm-up from changing the replacement's state.
        warmUpTask?.cancel()
        warmUpTask = nil
        ready = false
        lastError = nil
        lock.unlock()

        warmUp()
    }

    /// At most once; non-blocking. Callers poll `isReady`.
    func warmUp() {
        lock.lock()
        guard warmUpTask == nil else { lock.unlock(); return }
        let manager = manager
        let generation = configurationGeneration
        let attempt = PocketTtsCoreMLRecovery.beginModelLoad()
        let task = Task { [manager, weak self] in
            do {
                try await manager.initialize()
                PocketTtsCoreMLRecovery.finishModelLoad(attempt)
                self?.markReady(generation: generation)
            } catch is CancellationError {
                PocketTtsCoreMLRecovery.finishModelLoad(attempt)
            } catch {
                PocketTtsCoreMLRecovery.finishModelLoad(attempt)
                // Not retried automatically: the system voice answers meanwhile.
                let message = error.localizedDescription
                if self?.recordFailure(message, generation: generation) == true {
                    let report = "[canvas voice] PocketTTS unavailable, staying on the system voice — "
                        + "\(message)\n"
                    FileHandle.standardError.write(Data(report.utf8))
                }
            }
        }
        warmUpTask = task
        lock.unlock()
    }

    /// Talk waits here so the mic never opens before the selected voice can answer.
    func prepareForConversation() async throws {
        warmUp()
        while !readReady() {
            if let failure = loadFailure {
                throw PocketTtsPreparationError(message: failure)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func markReady(generation: Int) {
        lock.lock()
        guard generation == configurationGeneration else { lock.unlock(); return }
        ready = true
        lock.unlock()
    }

    /// False for a load superseded by a voice change, so its stale error is not surfaced.
    private func recordFailure(_ message: String, generation: Int? = nil) -> Bool {
        lock.lock()
        guard generation == nil || generation == configurationGeneration else {
            lock.unlock()
            return false
        }
        lastError = message
        lock.unlock()
        return true
    }

    private func readyManagerSnapshot() -> PocketTtsManager? {
        lock.lock(); defer { lock.unlock() }
        return ready ? manager : nil
    }

    private func setCurrentPlayer(_ player: AVAudioPlayer?) {
        lock.lock(); currentPlayer = player; lock.unlock()
    }

    func setOnGeneratedFrame(_ callback: (@Sendable (Int) -> Void)?) {
        lock.lock(); onGeneratedFrame = callback; lock.unlock()
    }

    func setOnPlaybackStarted(_ callback: (@Sendable () -> Void)?) {
        lock.lock(); onPlaybackStarted = callback; lock.unlock()
    }

    func setOnPlayedFrame(_ callback: (@Sendable () -> Void)?) {
        lock.lock(); onPlayedFrame = callback; lock.unlock()
    }

    private func deliverReports() {
        lock.lock()
        let reports = undeliveredReports
        undeliveredReports.removeAll(keepingCapacity: true)
        lock.unlock()
        for (playback, callback) in reports {
            if let callback { callback(playback) } else { SpeechTrace.played(playback) }
        }
    }

    /// Must be called with `lock` held.
    private func queueReportsLocked(_ reports: [UtterancePlayback]) {
        for playback in reports {
            undeliveredReports.append((playback, utteranceReports.removeValue(forKey: playback.id)))
        }
    }

    private func readCurrentPlayer() -> AVAudioPlayer? {
        lock.lock(); defer { lock.unlock() }
        return currentPlayer
    }

    // MARK: Reply-streaming session API

    /// One session per reply: the voice prefill is paid once and Mimi's decoder state carries across chunks.
    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        guard readReady() else { return false }

        // Never two model sessions contending for the ANE/GPU, e.g. a reply starting just after a barge-in.
        await cancelStreamingSession(waitForModelShutdown: true)

        // Take the manager after the shutdown await, so a stale ready check never uses the previous voice.
        guard let manager = readyManagerSnapshot() else { return false }

        let traceID = ModelTrace.start(component: "tts.pocket.streaming", input: ["sample_rate": frameFormat.sampleRate, "channels": frameFormat.channelCount, "media_retention": "metadata_only"])
        let session: PocketTtsSession
        do {
            try prepareFrameEngine()
            let engineAt = SpeechTrace.now()
            session = try await manager.makeSession()
            ModelTrace.event(traceID, stage: "session", data: ["session_id": String(describing: ObjectIdentifier(session))])
            let engine = frameEngine
            SpeechTrace.emit(String(
                format: "POCKET SESSION OPEN makeSession=%.1fms rate=%.0fHz ch=%d fmt=f32 "
                    + "runway=%d frames engineRunning=%@ out=%@",
                SpeechTrace.since(engineAt), frameFormat.sampleRate, frameFormat.channelCount,
                Self.initialFrameRunway, engine.isRunning ? "y" : "n",
                engine.outputNode.outputFormat(forBus: 0).sampleRate.description))
        } catch {
            ModelTrace.finish(traceID, error: error.localizedDescription)
            _ = recordFailure("Could not start PocketTTS streaming playback: \(error.localizedDescription)")
            let report = "[canvas voice] PocketTTS streaming setup failed — \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(report.utf8))
            Telemetry.shared.error(.tts, "tts_stream_setup_failed")
            return false
        }

        beginStreamingState(session: session, onStart: onStart)

        let traceSampleRate = frameFormat.sampleRate
        let task = Task { [weak self, session] in
            // `Task {}` inherits the caller's priority; logged so a log shows whether background work outranked the voice.
            SpeechTrace.emit(String(
                format: "FRAME CONSUMER priority=%d (%@) qos=%d",
                Task.currentPriority.rawValue,
                Self.priorityName(Task.currentPriority),
                qos_class_self().rawValue))
            var traceError: String?
            defer { ModelTrace.finish(traceID, error: traceError) }
            var firstFrame = true
            do {
                for try await frame in session.frames {
                    guard !Task.isCancelled else { traceError = "cancelled"; break }
                    if firstFrame { firstFrame = false; SpeechStart.mark(.bytes) }
                    ModelTrace.event(traceID, stage: "audio.frame", data: ["sample_count": frame.samples.count, "sample_rate": traceSampleRate, "utterance_index": String(describing: frame.utteranceIndex)])
                    self?.schedule(frame, from: session)
                }
            } catch {
                traceError = error.localizedDescription
                let report = "[canvas voice] PocketTTS frame stream failed — \(error.localizedDescription)\n"
                FileHandle.standardError.write(Data(report.utf8))
                Telemetry.shared.error(.tts, "tts_frame_stream_failed")
            }
            self?.sessionFinished(session)
        }
        setFrameTask(task, for: session)
        return true
    }

    /// Non-async: streamed text must never wait behind the decoder.
    func enqueueReply(_ chunk: SpeechChunk) async {
        // FluidAudio's `utteranceIndex` counts every non-empty text, so untagged text must still be counted.
        await enqueueReply(chunk, tag: UtteranceTag(id: 0, owner: nil, text: chunk.text)) { _ in }
    }

    /// The ledger learns the text before the session does; whitespace-only text is reported cut and never enqueued, keeping ordinals aligned.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        await enqueueReply(chunk, tag: tag, onStarted: {}, onPlayed: onPlayed)
    }

    /// `onStarted` can be up to one 80 ms frame late; a text cut before then never fires it.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onStarted: @escaping @Sendable () -> Void,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        let text = chunk.text
        let session = registerUtterance(tag, text: text, onStarted: onStarted, onPlayed: onPlayed)
        deliverReports()
        let traceID = ModelTrace.start(component: "tts.pocket.input", input: ["text": text, "utterance_id": String(describing: tag.id), "session_id": session.map { String(describing: ObjectIdentifier($0)) } ?? "none"])
        session?.enqueue(text)
        if session != nil { SpeechStart.mark(.sent, route: "pocket") }
        ModelTrace.finish(traceID, error: session == nil ? "no active session or empty text" : nil)
    }

    private func registerUtterance(_ tag: UtteranceTag, text: String,
                                   onStarted: @escaping @Sendable () -> Void,
                                   onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) -> PocketTtsSession? {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeSession,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            undeliveredReports.append((UtterancePlayback(tag: tag, outcome: .cut), onPlayed))
            return nil
        }
        utterances.enqueued(tag)
        utteranceReports[tag.id] = onPlayed
        utteranceStarts[tag.id] = onStarted
        return session
    }

    /// Does not wait for audio: the mic stays live through the tail so barge-in works.
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        let session = markInputFinished(onPlaybackFinished: onPlaybackFinished)
        session?.finish()
    }

    /// A replaced engine gets a fresh node and tap: a node moved to a new engine plays silently. The old node is not
    /// stopped here because that can deliver callbacks synchronously into this lock.
    private func prepareFrameEngine() throws {
        try sharedEngine.whilePlayerSetsUp("pocket player prepare") { try prepareFrameEngineHeld() }
    }

    private func prepareFrameEngineHeld() throws {
        lock.lock()
        defer { lock.unlock() }
        let engine = frameEngine
        if framePlayer.engine !== engine {
            // Never detach from a retired engine: it can throw.
            if framePlayer.engine != nil, echoReferenceTapInstalled {
                framePlayer.removeTap(onBus: 0)
            }
            framePlayer = AVAudioPlayerNode()
            echoReferenceTapInstalled = false
            engine.attach(framePlayer)
            engine.connect(framePlayer, to: engine.mainMixerNode, format: frameFormat)
        }
        installRenderedEchoReferenceTapLocked()
        if !engine.isRunning { try engine.start() }
    }

    /// Tapped in the render path, not at schedule time, so the TTS runway is not in the reference timeline. Own lock: render thread.
    private func installRenderedEchoReferenceTapLocked() {
        guard !echoReferenceTapInstalled else { return }
        let node = framePlayer
        node.installTap(onBus: 0, bufferSize: 1_024, format: frameFormat) { [weak self] buffer, _ in
            // No AVFoundation call here: a node property waits for the engine lock, which a configuration change holds while waiting for the tap lock.
            self?.publishRenderedEchoReference(buffer)
        }
        echoReferenceTapInstalled = true
    }

    private func publishRenderedEchoReference(_ buffer: AVAudioPCMBuffer) {
        echoReferenceLock.lock()
        let reference = echoReference
        let enabled = renderedEchoReferenceEnabled
        echoReferenceLock.unlock()
        guard enabled, let reference, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }

        // The tap is at 24 kHz; the bus keeps continuous 24 → 16 kHz resampler phase.
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        reference.publishFarEnd(samples, sampleRate: buffer.format.sampleRate)
    }

    private func schedule(_ frame: PocketTtsSynthesizer.AudioFrame, from session: PocketTtsSession) {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: frameFormat, frameCapacity: AVAudioFrameCount(frame.samples.count)
        ), let channel = buffer.floatChannelData?.pointee else { return }
        buffer.frameLength = AVAudioFrameCount(frame.samples.count)
        frame.samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: frame.samples.count)
        }

        let onStart: (@Sendable () -> Void)?
        let onFrame: (@Sendable (Int) -> Void)?
        let onPlayback: (@Sendable () -> Void)?
        var report: String?
        var starvationEnded: String?
        lock.lock()
        guard activeSession === session else { lock.unlock(); return }
        onFrame = onGeneratedFrame

        let frameSeconds = Double(frame.samples.count) / frameFormat.sampleRate
        let arrivedAt = SpeechTrace.now()
        if let last = traceLastGeneratedAt {
            let gap = arrivedAt - last
            traceMaxGenerationGap = max(traceMaxGenerationGap, gap)
            if gap > frameSeconds * 1000 { traceLateGenerations += 1 }
        }
        traceLastGeneratedAt = arrivedAt
        traceFramesGenerated += 1
        traceAudioSeconds += frameSeconds

        // A frame for a later text closes every earlier one.
        let attributed = utterances.generated(
            utteranceIndex: frame.utteranceIndex, chunkIndex: frame.chunkIndex,
            chunkCount: frame.chunkCount, frameIndex: frame.frameIndex)
        queueReportsLocked(attributed.completed)
        let ordinal = attributed.ordinal

        if let since = traceUnderrunSince {
            let starved = arrivedAt - since
            traceStarvedMilliseconds += starved
            traceUnderrunSince = nil
            starvationEnded = String(
                format: "UNDERRUN ENDED after %.1fms of silence (frame %d resumed the stream)",
                starved, traceFramesGenerated)
        }

        if didStartSessionPlayback {
            scheduleBufferLocked(buffer, from: session, ordinal: ordinal)
            onStart = nil
            onPlayback = nil
        } else {
            pendingInitialFrames.append((buffer, ordinal))
            if pendingInitialFrames.count >= Self.initialFrameRunway {
                for queued in pendingInitialFrames {
                    scheduleBufferLocked(queued.buffer, from: session, ordinal: queued.ordinal)
                }
                pendingInitialFrames.removeAll(keepingCapacity: true)
                didStartSessionPlayback = true
                onStart = sessionOnStart
                sessionOnStart = nil
                setRenderedEchoReferenceEnabled(true)
                // `play()` on a node whose engine is not running raises; `VoiceModel` cuts the reply on `.replaced`.
                if playerReadyToPlay(framePlayer, format: frameFormat, who: "pocket") { framePlayer.play() }
                tracePlaybackStartedAt = arrivedAt
                report = String(
                    format: "PLAYBACK STARTED runway=%d frames (%.0fms audio) "
                        + "%.1fms after session open, node=AVAudioPlayerNode rate=%.0fHz",
                    Self.initialFrameRunway, Double(Self.initialFrameRunway) * frameSeconds * 1000,
                    arrivedAt - traceSessionOpenedAt, frameFormat.sampleRate)
                onPlayback = onPlaybackStarted
            } else {
                onStart = nil
                onPlayback = nil
            }
        }
        tracePeakQueueDepth = max(tracePeakQueueDepth, scheduledSessionFrames)

        if traceFramesGenerated - traceLastReportedFrame >= Self.traceReportEvery {
            traceLastReportedFrame = traceFramesGenerated
            report = (report.map { $0 + "\n" } ?? "") + String(
                format: "FRAMES generated=%d played=%d queued=%d peak=%d audio=%.2fs "
                    + "late=%d maxGap=%.0fms underruns=%d starved=%.0fms renderDrift=%@",
                traceFramesGenerated, traceFramesPlayed, scheduledSessionFrames,
                tracePeakQueueDepth, traceAudioSeconds, traceLateGenerations,
                traceMaxGenerationGap, traceUnderruns, traceStarvedMilliseconds,
                renderDriftLocked())
        }
        lock.unlock()
        if let starvationEnded { SpeechTrace.emit(starvationEnded) }
        if let report { SpeechTrace.emit(report) }
        deliverReports()
        onFrame?(frame.samples.count)
        onPlayback?()
        onStart?()
    }

    private func sessionFinished(_ session: PocketTtsSession) {
        let onStart: (@Sendable () -> Void)?
        let onPlayback: (@Sendable () -> Void)?
        let onFinished: (@Sendable () -> Void)?
        lock.lock()
        guard activeSession === session else { lock.unlock(); return }
        // A short reply can end before the runway fills; release its buffered tail here.
        if !didStartSessionPlayback, !pendingInitialFrames.isEmpty {
            for queued in pendingInitialFrames {
                scheduleBufferLocked(queued.buffer, from: session, ordinal: queued.ordinal)
            }
            pendingInitialFrames.removeAll(keepingCapacity: true)
            didStartSessionPlayback = true
            onStart = sessionOnStart
            sessionOnStart = nil
            setRenderedEchoReferenceEnabled(true)
            // `play()` on a node whose engine is not running raises; `VoiceModel` cuts the reply on `.replaced`.
            if playerReadyToPlay(framePlayer, format: frameFormat, who: "pocket") { framePlayer.play() }
            onPlayback = onPlaybackStarted
        } else {
            onStart = nil
            onPlayback = nil
        }
        frameTask = nil
        sessionOnStart = nil
        sessionFrameStreamFinished = true
        queueReportsLocked(utterances.streamFinished())
        // Past this point an empty queue is the reply ending, not an underrun.
        traceUnderrunSince = nil
        let summary = sessionSummaryLocked("GENERATION COMPLETE")
        onFinished = takePlaybackFinishedIfDrainedLocked(session: session)
        lock.unlock()
        SpeechTrace.emit(summary)
        deliverReports()
        onPlayback?()
        onStart?()
        onFinished?()
    }

    private func cancelStreamingSession(waitForModelShutdown: Bool = false) async {
        let (session, task) = takeStreamingStateForCancellation()
        task?.cancel()

        // Do not await FluidAudio during a barge-in: its actor may be inside a non-preemptible CoreML call.
        let previousCancellation = pendingCancellationSnapshot()
        let cancellation: Task<Void, Never>?
        if let session {
            let next = Task {
                await previousCancellation?.value
                await session.cancel()
            }
            setPendingCancellation(next)
            cancellation = next
        } else {
            cancellation = previousCancellation
        }

        if waitForModelShutdown {
            await cancellation?.value
            clearPendingCancellation()
        }
    }

    /// Lock use stays in sync helpers so no lock is held across a suspension.
    private func beginStreamingState(
        session: PocketTtsSession, onStart: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        activeSession = session
        pendingInitialFrames.removeAll(keepingCapacity: true)
        didStartSessionPlayback = false
        sessionOnStart = onStart
        scheduledSessionFrames = 0
        sessionInputFinished = false
        sessionFrameStreamFinished = false
        sessionOnPlaybackFinished = nil
        utterances = UtteranceLedger()
        utteranceReports.removeAll()
        utteranceStarts.removeAll()
        traceFramesGenerated = 0
        traceFramesPlayed = 0
        traceAudioSeconds = 0
        traceLastGeneratedAt = nil
        traceMaxGenerationGap = 0
        traceLateGenerations = 0
        traceUnderruns = 0
        traceUnderrunSince = nil
        traceStarvedMilliseconds = 0
        traceSessionOpenedAt = SpeechTrace.now()
        tracePlaybackStartedAt = nil
        traceLastReportedFrame = 0
        tracePeakQueueDepth = 0
        lock.unlock()
    }

    /// Call with `lock` held; the caller writes it after unlocking. `realtime` below 1.0 means PocketTTS cannot keep up.
    private func sessionSummaryLocked(_ reason: String) -> String {
        let wall = SpeechTrace.since(tracePlaybackStartedAt ?? traceSessionOpenedAt)
        let realtime = wall > 0 ? traceAudioSeconds / (wall / 1000) : 0
        return String(
            format: "SESSION %@ frames=%d played=%d audio=%.2fs wall=%.0fms realtime=%.2fx "
                + "underruns=%d starved=%.0fms late=%d maxGap=%.0fms peakQueue=%d renderDrift=%@",
            reason, traceFramesGenerated, traceFramesPlayed, traceAudioSeconds, wall,
            realtime, traceUnderruns, traceStarvedMilliseconds, traceLateGenerations,
            traceMaxGenerationGap, tracePeakQueueDepth, renderDriftLocked())
    }

    private func setFrameTask(_ task: Task<Void, Never>, for session: PocketTtsSession) {
        lock.lock()
        if activeSession === session { frameTask = task }
        else { task.cancel() }
        lock.unlock()
    }

    private func pendingCancellationSnapshot() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return pendingSessionCancellation
    }

    private func setPendingCancellation(_ task: Task<Void, Never>) {
        lock.lock(); pendingSessionCancellation = task; lock.unlock()
    }

    private func clearPendingCancellation() {
        lock.lock(); pendingSessionCancellation = nil; lock.unlock()
    }

    /// Registers the callback before closing input: a short response's stream can finish immediately.
    private func markInputFinished(
        onPlaybackFinished: @escaping @Sendable () -> Void
    ) -> PocketTtsSession? {
        lock.lock()
        guard let session = activeSession else { lock.unlock(); onPlaybackFinished(); return nil }
        sessionOnPlaybackFinished = onPlaybackFinished
        sessionInputFinished = true
        let completeNow = takePlaybackFinishedIfDrainedLocked(session: session)
        lock.unlock()
        completeNow?()
        return session
    }

    /// Must be called with `lock` held.
    private func scheduleBufferLocked(_ buffer: AVAudioPCMBuffer, from session: PocketTtsSession,
                                      ordinal: Int?) {
        scheduledSessionFrames += 1
        framePlayer.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.framePlayedBack(from: session, ordinal: ordinal)
        }
    }

    private func framePlayedBack(from session: PocketTtsSession, ordinal: Int?) {
        let onFinished: (@Sendable () -> Void)?
        let onPlayed: (@Sendable () -> Void)?
        var textStarted: (@Sendable () -> Void)?
        var underrun: String?
        lock.lock()
        guard activeSession === session else { lock.unlock(); return }
        scheduledSessionFrames = max(0, scheduledSessionFrames - 1)
        traceFramesPlayed += 1
        onPlayed = onPlayedFrame
        if let ordinal {
            let frame = utterances.playedFrame(ordinal: ordinal)
            if let started = frame.started {
                textStarted = utteranceStarts.removeValue(forKey: started.id)
            }
            if let complete = frame.report { queueReportsLocked([complete]) }
        }

        // Underrun: the queue is empty while FluidAudio still produces. Recorded once per starvation; closed in `schedule`.
        if didStartSessionPlayback, scheduledSessionFrames == 0,
           !sessionFrameStreamFinished, traceUnderrunSince == nil {
            traceUnderruns += 1
            traceUnderrunSince = SpeechTrace.now()
            // An underrun lets the next announcement step aside to the system voice (`SpeechRoutePolicy`).
            contention.recordUnderrun()
            underrun = String(
                format: "UNDERRUN #%d — device queue empty after %d frames (%.2fs audio), "
                    + "generator still producing (last frame %.0fms ago)",
                traceUnderruns, traceFramesPlayed, traceAudioSeconds,
                SpeechTrace.since(traceLastGeneratedAt ?? SpeechTrace.now()))
        }
        onFinished = takePlaybackFinishedIfDrainedLocked(session: session)
        lock.unlock()
        if let underrun { SpeechTrace.emit(underrun) }
        textStarted?()
        deliverReports()
        onPlayed?()
        onFinished?()
    }

    /// Only after input closed, the PCM stream closed, and every frame played. Must be called with `lock` held.
    private func takePlaybackFinishedIfDrainedLocked(
        session: PocketTtsSession
    ) -> (@Sendable () -> Void)? {
        guard activeSession === session,
              sessionInputFinished,
              sessionFrameStreamFinished,
              scheduledSessionFrames == 0
        else { return nil }
        let callback = sessionOnPlaybackFinished
        // Keep the rendered tail until the mic catches up; only interruption drops it.
        setRenderedEchoReferenceEnabled(false)
        echoReferenceSnapshot()?.replyEnded()
        activeSession = nil
        frameTask = nil
        pendingInitialFrames.removeAll(keepingCapacity: true)
        sessionOnStart = nil
        sessionOnPlaybackFinished = nil
        didStartSessionPlayback = false
        sessionInputFinished = false
        sessionFrameStreamFinished = false
        // Reported cut rather than dropped: one report per enqueue is the contract.
        queueReportsLocked(utterances.cancelled())
        utteranceStarts.removeAll()
        return callback
    }

    private func hasSomethingToCancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return activeSession != nil || currentPlayer != nil
    }

    private func takeStreamingStateForCancellation() -> (PocketTtsSession?, Task<Void, Never>?) {
        lock.lock()
        let session = activeSession
        let task = frameTask
        let summary: String? = session == nil ? nil : sessionSummaryLocked("CANCELLED reason=barge-in/interrupt")
        activeSession = nil
        frameTask = nil
        pendingInitialFrames.removeAll(keepingCapacity: true)
        sessionOnStart = nil
        sessionOnPlaybackFinished = nil
        scheduledSessionFrames = 0
        sessionInputFinished = false
        sessionFrameStreamFinished = false
        didStartSessionPlayback = false
        queueReportsLocked(utterances.cancelled())
        utteranceStarts.removeAll()
        let node = framePlayer
        lock.unlock()

        // Outside the lock: `stop()` may deliver completion callbacks synchronously, which take this lock and would deadlock.
        setRenderedEchoReferenceEnabled(false)
        node.stop()
        // The queued reference describes audio just thrown away; keeping it would damage the user's voice.
        echoReferenceSnapshot()?.replyInterrupted()
        if let summary { SpeechTrace.emit(summary) }
        deliverReports()
        return (session, task)
    }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        let traceID = ModelTrace.start(component: "tts.pocket.batch", input: ["text": chunk.text, "media_retention": "metadata_only"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        let data: Data
        do {
            guard let manager = readyManagerSnapshot() else { traceError = "model not ready"; return }
            SpeechStart.mark(.sent, route: "pocket-batch")
            data = try await manager.synthesize(text: chunk.text)
            SpeechStart.mark(.bytes)
        } catch {
            traceError = error.localizedDescription
            let report = "[canvas voice] PocketTTS synthesis failed — \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(report.utf8))
            Telemetry.shared.error(.tts, "tts_synthesis_failed")
            return
        }

        do {
            let avPlayer = try AVAudioPlayer(data: data)
            ModelTrace.event(traceID, stage: "audio.output", data: ["byte_count": data.count, "duration_seconds": avPlayer.duration, "channels": avPlayer.numberOfChannels, "format": avPlayer.format.description])
            avPlayer.delegate = self
            setCurrentPlayer(avPlayer)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.continuation = continuation
                // AVAudioPlayer has no start callback, so this timing is not exact; nothing routes here in production.
                onStart()
                avPlayer.play()
            }
        } catch {
            traceError = error.localizedDescription
            let report = "[canvas voice] PocketTTS playback failed — \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(report.utf8))
            Telemetry.shared.error(.tts, "tts_playback_failed")
        }
    }

    func cancelCurrent() async {
        // `FallbackUtterancePlayer.cancelCurrent` calls every player, so trace only when there is something to cancel.
        let tracing = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
            && hasSomethingToCancel()
        if tracing {
            FileHandle.standardError.write(Data("[canvas frame] PocketTTS cancelCurrent -> cancelling active streaming session and queued playback\n".utf8))
        }
        await cancelStreamingSession()
        if tracing {
            FileHandle.standardError.write(Data("[canvas frame] PocketTTS cancelCurrent completed; interruption reset may continue\n".utf8))
        }
        let player = readCurrentPlayer()
        player?.stop()
        resume()
    }

    /// At most once: decode-error and finish callbacks can both arrive, and resuming twice traps.
    private func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private struct PocketTtsPreparationError: LocalizedError {
    let message: String

    var errorDescription: String? {
        "PocketTTS could not initialize: \(message)"
    }
}

extension PocketTtsUtterancePlayer: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        resume()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        resume()
    }
}

/// `AVAudioPlayerNode.play()` on a disconnected node raises an uncatchable ObjC exception: play only when attached and connected.
/// Reads nothing from the engine: those properties wait for the engine lock and can hang capture start.
private func playerReadyToPlay(_ node: AVAudioPlayerNode, format: AVAudioFormat?, who: String) -> Bool {
    guard let engine = node.engine else {
        PlaybackDiag.log("player start skipped who=\(who) reason=not-attached")
        return false
    }
    guard engine.isRunning else {
        PlaybackDiag.log("player start skipped who=\(who) reason=engine-not-running engine=\(PlaybackDiag.id(engine))")
        return false
    }
    var repaired: [String] = []
    let mixer = engine.mainMixerNode
    if engine.outputConnectionPoints(for: mixer, outputBus: 0).isEmpty {
        engine.connect(mixer, to: engine.outputNode, format: nil)
        repaired.append("mixer-to-output")
    }
    if engine.outputConnectionPoints(for: node, outputBus: 0).isEmpty {
        engine.connect(node, to: mixer, format: format)
        repaired.append("player-to-mixer")
    }
    guard !repaired.isEmpty else { return true }
    let ready = engine.isRunning
        && !engine.outputConnectionPoints(for: node, outputBus: 0).isEmpty
        && !engine.outputConnectionPoints(for: mixer, outputBus: 0).isEmpty
    PlaybackDiag.log("player start repaired who=\(who) engine=\(PlaybackDiag.id(engine)) "
        + "connections=\(repaired.joined(separator: ",")) ready=\(ready)")
    if !ready { PlaybackDiag.log("player start skipped who=\(who) reason=still-disconnected") }
    return ready
}

private func diagEngineState(_ engine: AVAudioEngine?, inputVP: Bool? = nil) -> String {
    guard let engine else { return "engine=nil" }
    return "engine=\(PlaybackDiag.id(engine)) in_vp=\(inputVP.map { String($0) } ?? "unread")"
}

private func diagFormat(_ format: AVAudioFormat) -> String {
    "\(Int(format.sampleRate))Hz/\(format.channelCount)ch"
}

private final class BicyclePlayerNodeSink: BicycleAudioSink, @unchecked Sendable {
    struct UnsupportedFormat: Error {}

    private let lock = NSLock()
    /// Apple's voice processing only cancels what this engine renders.
    private let sharedEngine: SharedAudioEngine
    /// One node per engine; guarded by `lock`. Read it into a local so a reply never schedules on one node and plays another.
    private var player = AVAudioPlayerNode()
    private var format: AVAudioFormat?

    init(sharedEngine: SharedAudioEngine) {
        self.sharedEngine = sharedEngine
    }

    // MARK: - Echo reference
    // Own lock: the tap runs on Core Audio's render thread and must not queue behind `lock`.

    private let echoReferenceLock = NSLock()
    private var echoReference: EchoReferenceBus?
    private var echoReferenceEnabled = false
    private var echoScheduledBuffers = 0
    /// Bumped by `stop()`, so callbacks for discarded buffers cannot close the next reply's window.
    private var echoGeneration = 0
    private var echoTapInstalled = false
    private var echoTapBuffersPublished = 0
    private var echoFramesPublished = 0
    private var echoTapBuffersOutsideWindow = 0
    private var echoTapBuffersWithoutBus = 0
    private var echoPublishedRate: Double = 0
    private var echoWindowOpenedAt: UInt64 = 0
    private var farEndMeter = FarEndLevelMeter()
    private static let tracingFarEnd = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
    private static func writeFarEnd(_ line: String) {
        let t = Int(ProcessInfo.processInfo.systemUptime * 1000)
        DispatchQueue.global(qos: .utility).async {
            FileHandle.standardError.write(Data("[canvas frame] t=\(t) bicycle \(line)\n".utf8))
        }
    }

    private let diagLock = NSLock()
    private var diagGeneration = -1
    private var diagScheduled = 0
    private var diagPlayed = 0
    private var diagFlushed = 0
    private var diagFirstScheduleMs: UInt64 = 0
    private var diagStoppedGeneration = -1

    private func diagBufferScheduled(generation: Int) -> Bool {
        diagLock.lock(); defer { diagLock.unlock() }
        let first = generation != diagGeneration
        if first {
            diagGeneration = generation
            diagScheduled = 0
            diagPlayed = 0
            diagFlushed = 0
            diagFirstScheduleMs = PlaybackDiag.nowMs()
        }
        diagScheduled += 1
        return first
    }

    private func diagBufferCallback(generation: Int) {
        diagLock.lock()
        guard generation == diagGeneration else {
            diagLock.unlock()
            PlaybackDiag.log("player callback stale gen=\(generation) current_gen=\(diagGeneration)")
            return
        }
        let flushed = diagStoppedGeneration == generation
        if flushed { diagFlushed += 1 } else { diagPlayed += 1 }
        let firstPlayed = !flushed && diagPlayed == 1
        let since = PlaybackDiag.nowMs() &- diagFirstScheduleMs
        let scheduled = diagScheduled, played = diagPlayed, flushedCount = diagFlushed
        diagLock.unlock()
        if firstPlayed || (flushed && flushedCount == 1) {
            PlaybackDiag.log("player callback-first \(flushed ? "flushed-after-stop" : "played") gen=\(generation) "
                + "ms_since_first_schedule=\(since) scheduled=\(scheduled) played=\(played) flushed=\(flushedCount)")
            GuideTourTap.post("player_callback_first", [
                "result": .string(flushed ? "flushed_after_stop" : "played"),
                "ms_since_first_schedule": .int(Int(since)), "scheduled": .int(scheduled), "played": .int(played),
                "flushed": .int(flushedCount)])
        }
    }

    private func diagWatch(generation: Int, checkpoints: [Int], elapsed: Int = 0) {
        guard let next = checkpoints.first else { return }
        PlaybackDiag.later(ms: next - elapsed) { [weak self] in
            guard let self else { return }
            self.diagLock.lock()
            let current = self.diagGeneration
            let scheduled = self.diagScheduled, played = self.diagPlayed, flushed = self.diagFlushed
            self.diagLock.unlock()
            self.lock.lock()
            let node = self.player
            self.lock.unlock()
            let engine = node.engine
            let isPlaying = node.isPlaying
            let render = node.lastRenderTime
            let playerTime = render.flatMap { node.playerTime(forNodeTime: $0) }
            let isShared = engine != nil && engine === self.sharedEngine.engine
            let renderText = render.map { "\($0.sampleTime)" } ?? "nil"
            let playerText = playerTime.map { "\($0.sampleTime)" } ?? "nil"
            PlaybackDiag.log("player watch +\(next)ms gen=\(generation) current_gen=\(current) "
                + "scheduled=\(scheduled) played=\(played) flushed=\(flushed) player_playing=\(isPlaying) "
                + "engine=\(PlaybackDiag.id(engine)) engine_running=\(engine.map { String($0.isRunning) } ?? "nil") "
                + "engine_is_shared=\(isShared) last_render_sample=\(renderText) player_sample=\(playerText)")
            guard current == generation, played == 0 else { return }
            self.diagWatch(generation: generation, checkpoints: Array(checkpoints.dropFirst()), elapsed: next)
        }
    }

    func useEchoReference(_ reference: EchoReferenceBus?) {
        echoReferenceLock.lock()
        echoReference = reference
        echoReferenceLock.unlock()
    }

    /// Call under `lock`; a reconnect at a new rate reinstalls the tap so its buffers carry that rate.
    private func installEchoTapLocked() {
        let node = player
        if echoTapInstalled { node.removeTap(onBus: 0) }
        node.installTap(onBus: 0, bufferSize: 1_024, format: nil) { [weak self] buffer, _ in
            // No AVFoundation call here: a node property waits for the engine lock, which a configuration change holds while waiting for the tap lock.
            self?.publishRenderedEchoReference(buffer)
        }
        echoTapInstalled = true
    }

    private func publishRenderedEchoReference(_ buffer: AVAudioPCMBuffer) {
        echoReferenceLock.lock()
        let reference = echoReference
        let enabled = echoReferenceEnabled
        var farEndLine: String?
        if Self.tracingFarEnd, enabled, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            let count = Int(buffer.frameLength)
            var sum: Float = 0
            for index in 0..<count { sum += channel[index] * channel[index] }
            let rms = (sum / Float(count)).squareRoot() * player.volume
            farEndLine = farEndMeter.observe(rms: rms, frames: count, sampleRate: buffer.format.sampleRate)
        }
        defer { if let farEndLine { Self.writeFarEnd(farEndLine) } }
        if !enabled {
            echoTapBuffersOutsideWindow += 1
        } else if reference == nil {
            echoTapBuffersWithoutBus += 1
        } else if buffer.frameLength > 0 {
            echoTapBuffersPublished += 1
            echoFramesPublished += Int(buffer.frameLength)
            echoPublishedRate = buffer.format.sampleRate
        }
        echoReferenceLock.unlock()
        guard enabled, let reference, let channel = buffer.floatChannelData?[0],
              buffer.frameLength > 0 else { return }
        // Channel 0 only. The rate is the buffer's own (from `response.started`), not an assumed 24 kHz.
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        reference.publishFarEnd(samples, sampleRate: buffer.format.sampleRate)
    }

    private func echoBufferScheduled() -> Int {
        echoReferenceLock.lock()
        defer { echoReferenceLock.unlock() }
        echoScheduledBuffers += 1
        if !echoReferenceEnabled { resetEchoWindowCountsLocked() }
        echoReferenceEnabled = true
        return echoGeneration
    }

    private func resetEchoWindowCountsLocked() {
        echoTapBuffersPublished = 0
        echoFramesPublished = 0
        echoTapBuffersOutsideWindow = 0
        echoTapBuffersWithoutBus = 0
        echoWindowOpenedAt = DispatchTime.now().uptimeNanoseconds
    }

    /// Built under `echoReferenceLock`; the caller writes it after unlocking.
    private func echoWindowLogLocked(_ how: String) -> String? {
        guard echoReference != nil else { return nil }
        let open = Double(DispatchTime.now().uptimeNanoseconds &- echoWindowOpenedAt) / 1e9
        let seconds = echoPublishedRate > 0 ? Double(echoFramesPublished) / echoPublishedRate : 0
        return String(
            format: "[canvas voice] bicycle echo reference %@: published %d frames (%.2fs at %.0f Hz) "
                + "in %d tap buffers over a %.2fs window; tap buffers outside the window %d, "
                + "without a bus %d; tap installed %@",
            how, echoFramesPublished, seconds, echoPublishedRate, echoTapBuffersPublished, open,
            echoTapBuffersOutsideWindow, echoTapBuffersWithoutBus, echoTapInstalled ? "yes" : "no")
    }

    /// The bus keeps the rendered tail until the microphone consumes it; the next scheduled buffer reopens the window.
    private func echoBufferPlayed(generation: Int) {
        echoReferenceLock.lock()
        guard generation == echoGeneration, echoScheduledBuffers > 0 else {
            echoReferenceLock.unlock()
            return
        }
        echoScheduledBuffers -= 1
        let ended = echoScheduledBuffers == 0 && echoReferenceEnabled
        if ended { echoReferenceEnabled = false }
        let reference = echoReference
        let line = ended ? echoWindowLogLocked("window closed") : nil
        let farEndLine = ended ? farEndMeter.flush() : nil
        echoReferenceLock.unlock()
        if let farEndLine, Self.tracingFarEnd { Self.writeFarEnd(farEndLine + " (reply ended)") }
        if ended { reference?.replyEnded() }
        if let line { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    }

    private func echoPlaybackStopped() {
        echoReferenceLock.lock()
        let wasOpen = echoReferenceEnabled || echoScheduledBuffers > 0
        let line = wasOpen ? echoWindowLogLocked("stopped") : nil
        if let farEndLine = farEndMeter.flush(), Self.tracingFarEnd {
            Self.writeFarEnd(farEndLine + " (reply stopped)")
        }
        echoGeneration &+= 1
        echoScheduledBuffers = 0
        echoReferenceEnabled = false
        let reference = echoReference
        echoReferenceLock.unlock()
        if wasOpen { reference?.replyInterrupted() }
        if let line { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    }

    /// The connection carries the sample rate, so a changed format means reconnecting (else wrong pitch).
    /// A node is never moved between engines: one moved from a freed engine plays silently.
    func prepare(format announced: BicycleAudioFormat) throws {
        try sharedEngine.whilePlayerSetsUp("bicycle player prepare") { try prepareHeld(format: announced) }
    }

    private func prepareHeld(format announced: BicycleAudioFormat) throws {
        guard let wanted = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: announced.sampleRate,
            channels: AVAudioChannelCount(max(1, announced.channels)), interleaved: false)
        else { throw UnsupportedFormat() }

        lock.lock()
        defer { lock.unlock() }
        let engine = sharedEngine.engine
        var node = player
        let diagRunningBefore = engine.isRunning
        let diagPlayingBefore = node.isPlaying
        let diagOldEngine = node.engine
        if let format, format == wanted, node.engine === engine, engine.isRunning {
            PlaybackDiag.log("player prepare branch=reuse engine=\(PlaybackDiag.id(engine)) "
                + "engine_running=\(engine.isRunning) player_playing=\(node.isPlaying)")
            return
        }
        let diagBranch = node.engine === engine ? "reconnect-same-engine" : "move-engine"
        let diagNewNode = node.engine !== engine
        if node.engine === engine {
            node.stop()
            engine.disconnectNodeOutput(node)
        } else {
            // Move the echo generation on first so the old node's callbacks do not count. Never detach from a retired engine: it can throw.
            echoPlaybackStopped()
            if node.engine != nil {
                node.stop()
                if echoTapInstalled { node.removeTap(onBus: 0) }
            }
            node = AVAudioPlayerNode()
            player = node
            echoTapInstalled = false
            engine.attach(node)
        }
        engine.connect(node, to: engine.mainMixerNode, format: wanted)
        format = wanted
        installEchoTapLocked()
        let diagStartCalled = !engine.isRunning
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                PlaybackDiag.log("player prepare start failed branch=\(diagBranch) engine=\(PlaybackDiag.id(engine)) "
                    + "error=\(error.localizedDescription)")
                throw error
            }
        }
        PlaybackDiag.log("player prepare branch=\(diagBranch) new_node=\(diagNewNode) "
            + "old=\(PlaybackDiag.id(diagOldEngine)) "
            + "new=\(PlaybackDiag.id(engine)) format=\(diagFormat(wanted)) "
            + "engine_running_before=\(diagRunningBefore) engine_running_after=\(engine.isRunning) "
            + "player_playing_before=\(diagPlayingBefore) player_playing_after=\(node.isPlaying) "
            + "mixer_out=\(diagFormat(engine.mainMixerNode.outputFormat(forBus: 0))) "
            + "output_node_out=\(diagFormat(engine.outputNode.outputFormat(forBus: 0))) "
            + "out_vp=\(engine.outputNode.isVoiceProcessingEnabled) start_called=\(diagStartCalled)")
        FileHandle.standardError.write(Data(
            ("[canvas voice] bicycle player connected at \(Int(wanted.sampleRate)) Hz "
             + "\(wanted.channelCount) ch, engine running=\(engine.isRunning), echo tap installed\n").utf8))
    }

    func schedule(samples: [Float], onPlayed: @escaping @Sendable () -> Void) {
        lock.lock()
        let format = self.format
        let node = player
        lock.unlock()
        guard let format else { return }

        // Bicycle sends interleaved frames; `AVAudioPCMBuffer` is non-interleaved, so split per channel.
        let channels = Int(format.channelCount)
        let frames = samples.count / channels
        guard frames > 0, let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)
        ), let channelData = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        if channels == 1 {
            samples.withUnsafeBufferPointer { source in
                channelData[0].update(from: source.baseAddress!, count: frames)
            }
        } else {
            for channel in 0..<channels {
                for frame in 0..<frames {
                    channelData[channel][frame] = samples[frame * channels + channel]
                }
            }
        }
        // `.dataPlayedBack`, not `.dataConsumed`: the session derives the audible tail from this.
        let generation = echoBufferScheduled()
        if diagBufferScheduled(generation: generation) {
            let diagEngine = node.engine
            PlaybackDiag.log("player schedule-first gen=\(generation) frames=\(frames) "
                + "engine=\(PlaybackDiag.id(diagEngine)) shared=\(PlaybackDiag.id(sharedEngine.engine))")
            diagWatch(generation: generation, checkpoints: [500, 2_000, 5_000])
        }
        // Replacing the engine delivers this for every queued buffer; a buffer on a retired engine is not reported played.
        let scheduledOn = node.engine.map(ObjectIdentifier.init)
        let shared = sharedEngine
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            if let scheduledOn, scheduledOn != ObjectIdentifier(shared.engine) {
                self?.retiredEngineCallback(generation: generation)
                return
            }
            self?.diagBufferCallback(generation: generation)
            // A stale generation is a buffer `stop()` flushed, not one that played.
            guard self?.isCurrentEchoGeneration(generation) == true else { return }
            self?.echoBufferPlayed(generation: generation)
            onPlayed()
        }
    }

    private func isCurrentEchoGeneration(_ generation: Int) -> Bool {
        echoReferenceLock.lock(); defer { echoReferenceLock.unlock() }
        return generation == echoGeneration
    }

    private var retiredLoggedGeneration = -1
    private func retiredEngineCallback(generation: Int) {
        diagLock.lock()
        let first = retiredLoggedGeneration != generation
        retiredLoggedGeneration = generation
        diagLock.unlock()
        if first {
            PlaybackDiag.log("player buffers flushed by an engine swap gen=\(generation); "
                + "the line is left open to be cut and said again on the new engine")
        }
    }

    func startIfNeeded() {
        // Not while the microphone sets the engine up: the node's graph may be changing.
        sharedEngine.whilePlayerSetsUp("bicycle player start") { startHeld() }
    }

    private func startHeld() {
        lock.lock(); defer { lock.unlock() }
        let node = player
        let diagEngine = node.engine
        let diagPrefix = "player start-if-needed engine=\(PlaybackDiag.id(diagEngine)) "
            + "is_shared=\(diagEngine != nil && diagEngine === sharedEngine.engine) "
            + "engine_running=\(diagEngine?.isRunning == true) player_playing_before=\(node.isPlaying)"
        guard node.engine?.isRunning == true, !node.isPlaying else {
            let reason = node.engine?.isRunning == true ? "already-playing" : "engine-not-running"
            PlaybackDiag.log("\(diagPrefix) action=skipped reason=\(reason)")
            return
        }
        guard playerReadyToPlay(node, format: format, who: "bicycle") else { return }
        node.play()
        PlaybackDiag.log("\(diagPrefix) action=play player_playing_after=\(node.isPlaying)")
    }

    /// Can deliver callbacks synchronously, so nothing here may hold a lock the session also takes.
    func stop() {
        lock.lock()
        let node = player
        lock.unlock()
        let running = node.engine != nil
        let diagPlaying = node.isPlaying
        diagLock.lock()
        let diagGen = diagGeneration
        let diagCounts = "scheduled=\(diagScheduled) played=\(diagPlayed) flushed=\(diagFlushed)"
        diagStoppedGeneration = diagGeneration
        diagLock.unlock()
        PlaybackDiag.log("player stop gen=\(diagGen) \(diagCounts) player_playing_before=\(diagPlaying)")
        // Before `stop()`, so the synchronously delivered callbacks are already stale.
        echoPlaybackStopped()
        if running { node.stop() }
    }
}

/// One socket per assistant reply; PCM frames are scheduled as they arrive. Protocol work is `BicycleCloudSpeechSession`.
final class BicycleCloudUtterancePlayer: NSObject, ReplyStreamingUtterancePlaying, @unchecked Sendable {
    /// Also the speech chain's transport: `BicycleChainSender` sends `reply.generate` on this socket.
    let session: BicycleCloudSpeechSession
    private let sink: BicyclePlayerNodeSink

    init(sharedEngine: SharedAudioEngine = SharedAudioEngine()) {
        let sink = BicyclePlayerNodeSink(sharedEngine: sharedEngine)
        self.sink = sink
        session = BicycleCloudSpeechSession(
            opener: WebSocketSpeechSocketOpener(connector: URLSessionWebSocketConnector()), sink: sink)
        super.init()
    }

    func useEchoReference(_ reference: EchoReferenceBus?) {
        sink.useEchoReference(reference)
    }

    /// Not awaited: Bicycle dials Nari behind it, and waiting would put that dial on the reply path.
    func beginConversation(voice: String, board: String? = nil) {
        let session = session
        session.setBoard(board)
        Task { await session.connect(voice: voice) }
    }

    func endConversation() {
        let session = session
        Task { await session.disconnect() }
    }

    func updateVoice(_ voice: String) {
        let session = session
        Task { await session.setVoice(voice) }
    }

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        await session.beginReply(voice: AppSettings.current.ttsVoice, onStart: onStart)
    }

    /// An announcement never takes a reply the server is already generating.
    func beginReply(kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async -> Bool {
        await session.beginReply(voice: AppSettings.current.ttsVoice, kind: kind, onStart: onStart)
    }

    func enqueueReply(_ chunk: SpeechChunk) async {
        await session.enqueue(chunk)
    }

    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        await session.enqueue(chunk, tag: tag, onPlayed: onPlayed)
    }

    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onStarted: @escaping @Sendable () -> Void,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        await session.enqueue(chunk, tag: tag, onStarted: onStarted, onPlayed: onPlayed)
    }

    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        await session.finish(onPlaybackFinished: onPlaybackFinished)
    }

    /// The drained moment comes seconds before `reply.done`; a held gist's wait starts from it.
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                     onDrained: @escaping @Sendable () -> Void) async {
        await session.finish(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained)
    }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        _ = await speak(chunk, onStart: onStart)
    }

    /// `false`: failed before audio, caller may use the system voice. An interruption returns `true` so no fallback speaks after Stop.
    func speak(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async -> Bool {
        await session.speakOnce(chunk, voice: AppSettings.current.ttsVoice, onStart: onStart)
    }

    func cancelCurrent() async {
        await session.cancel()
    }

    var playedReplySeconds: Double? { session.playedReplySeconds }

    var lastDrainWasCertain: Bool { session.lastDrainWasCertain }

    func silenceNow() {
        session.silenceNow()
    }
}

/// Never leaves the user with no voice: an unready PocketTTS falls back to the system voice and reports it once via `onFallback`.
/// A plain class, not an actor: both players synchronise themselves, and more isolation would add suspension points to the hot path.
final class FallbackUtterancePlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
    private let system: SystemUtterancePlayer
    private let pocket: PocketTtsUtterancePlayer
    private let bicycle: BicycleCloudUtterancePlayer
    /// Read fresh on every call: Settings reloads voice tuning live.
    private let engine: @Sendable () -> TTSEngineChoice
    /// A `var`: `VoiceModel` cannot capture `self` until its own properties, including this player, are initialized.
    private var onFallback: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    /// One notice per fallback reason, not one per chunk.
    private var reportedNotReady = false
    private var reportedFailure = false
    /// `enqueueReply`/`finishReply` route by this, so a mid-reply Settings change cannot split a reply across engines.
    private var streamingEngine: TTSEngineChoice?
    private var drainingEngine: TTSEngineChoice?

    init(
        system: SystemUtterancePlayer,
        pocket: PocketTtsUtterancePlayer,
        bicycle: BicycleCloudUtterancePlayer = BicycleCloudUtterancePlayer(),
        engine: @escaping @Sendable () -> TTSEngineChoice,
        onFallback: (@Sendable (String) -> Void)? = nil
    ) {
        self.system = system
        self.pocket = pocket
        self.bicycle = bicycle
        self.engine = engine
        self.onFallback = onFallback
    }

    func setOnFallback(_ callback: (@Sendable (String) -> Void)?) {
        lock.lock(); onFallback = callback; lock.unlock()
    }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        await play(chunk, kind: .reply, onStart: onStart)
    }

    func play(_ chunk: SpeechChunk, kind: PlaybackKind,
              onStart: @escaping @Sendable () -> Void) async {
        if engine() == .bicycle {
            if !(await bicycle.speak(chunk, onStart: onStart)) {
                reportOnce(&reportedFailure, "Bicycle Cloud could not speak this reply. Using the system voice.", fromCloud: true)
                await system.play(chunk, onStart: onStart)
            }
            return
        }
        switch await decideRoute(kind: kind, traceLabel: "per-utterance") {
        case .systemVoice: await system.play(chunk, onStart: onStart)
        case .pocketTTS: await pocket.play(chunk, onStart: onStart)
        }
    }

    func prepareForConversation() async throws {
        guard engine() == .pocket else { return }
        try await pocket.prepareForConversation()
    }

    /// Does nothing unless the person chose PocketTTS: never fetch 939 MB unasked. Idempotent.
    func prepareForAnnouncements() {
        guard engine() == .pocket else { return }
        pocket.warmUp()
    }

    func setOnGeneratedFrame(_ callback: (@Sendable (Int) -> Void)?) {
        pocket.setOnGeneratedFrame(callback)
    }

    func setOnPlaybackStarted(_ callback: (@Sendable () -> Void)?) {
        pocket.setOnPlaybackStarted(callback)
    }

    func setOnPlayedFrame(_ callback: (@Sendable () -> Void)?) {
        pocket.setOnPlayedFrame(callback)
    }

    /// `false` sends `SpeechQueue` to `play`, which keeps the system-voice fallback while PocketTTS loads.
    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        await beginReply(kind: .reply, onStart: onStart)
    }

    func beginReply(kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async -> Bool {
        // `false` falls through to `play`, which tries Bicycle once more, then the system voice.
        if engine() == .bicycle {
            let opened = await bicycle.beginReply(kind: kind, onStart: onStart)
            setStreamingEngine(opened ? .bicycle : nil)
            SpeechTrace.emit("ROUTE Bicycle Cloud kind=\(kind.rawValue) streaming session "
                             + (opened ? "opened" : "unavailable"))
            return opened
        }
        switch await decideRoute(kind: kind, traceLabel: "streaming session") {
        case .systemVoice:
            setStreamingEngine(nil)
            return false
        case .pocketTTS:
            let opened = await pocket.beginReply(onStart: onStart)
            setStreamingEngine(opened ? .pocket : nil)
            return opened
        }
    }

    private func setStreamingEngine(_ choice: TTSEngineChoice?) {
        lock.lock(); streamingEngine = choice; lock.unlock()
    }

    private func setDrainingEngine(_ choice: TTSEngineChoice?) {
        lock.lock(); drainingEngine = choice; lock.unlock()
    }

    private func currentStreamingEngine() -> TTSEngineChoice? {
        lock.lock(); defer { lock.unlock() }
        return streamingEngine
    }

    /// Emits one ROUTE line per utterance with its reason; later timing lines are read against it.
    private func decideRoute(kind: PlaybackKind,
                             traceLabel: String) async -> SpeechRoutePolicy.Route {
        let choice = engine()
        guard choice == .pocket else {
            SpeechTrace.emit("ROUTE system voice (selected engine is .system) kind=\(kind.rawValue)")
            return .systemVoice
        }

        // Idempotent; here too so an utterance before any wiring still triggers the fetch.
        pocket.warmUp()

        // An announcement gets a short bounded wait (`announcementReadinessBudget`); a reply never waits.
        var ready = await pocket.isReady
        if !ready, kind == .announcement {
            ready = await waitForPocket(within: SpeechRoutePolicy.announcementReadinessBudget)
        }

        let contended = pocket.contention.isContended()
        let route = SpeechRoutePolicy.route(kind: kind, choice: choice,
                                            pocketReady: ready, contended: contended)

        if route == .systemVoice {
            if !ready {
                if let failure = pocket.loadFailure {
                    reportOnce(&reportedFailure,
                               "PocketTTS could not load — \(failure). Using the system voice.",
                               fromCloud: false)
                } else {
                    reportOnce(&reportedNotReady,
                               "PocketTTS is still loading. Using the system voice for now.",
                               fromCloud: false)
                }
                SpeechTrace.emit(
                    "ROUTE system voice (PocketTTS not ready) kind=\(kind.rawValue) \(traceLabel)")
            } else {
                SpeechTrace.emit(
                    "ROUTE system voice (recent UNDERRUN — announcement steps aside) "
                    + "kind=\(kind.rawValue) \(traceLabel)")
            }
        } else {
            SpeechTrace.emit("ROUTE PocketTTS kind=\(kind.rawValue) \(traceLabel)")
        }
        return route
    }

    /// A poll: readiness is a non-blocking snapshot with nothing to await.
    private func waitForPocket(within budget: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(budget)
        while Date() < deadline {
            if await pocket.isReady { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await pocket.isReady
    }

    func enqueueReply(_ chunk: SpeechChunk) async {
        switch currentStreamingEngine() {
        case .bicycle: await bicycle.enqueueReply(chunk)
        case .pocket: await pocket.enqueueReply(chunk)
        case .system, nil: await play(chunk, kind: .announcement, onStart: {})
        }
    }

    /// With no owning engine (after `finishReply`, before the tail drains), speak through `play`, not PocketTTS, which would drop it.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        switch currentStreamingEngine() {
        case .bicycle:
            await bicycle.enqueueReply(chunk, tag: tag, onPlayed: onPlayed)
        case .pocket:
            await pocket.enqueueReply(chunk, tag: tag, onPlayed: onPlayed)
        case .system, nil:
            await play(chunk, kind: .announcement, onStart: {})
            onPlayed(UtterancePlayback(tag: tag, outcome: .complete))
        }
    }

    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onStarted: @escaping @Sendable () -> Void,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        switch currentStreamingEngine() {
        case .bicycle:
            await bicycle.enqueueReply(chunk, tag: tag, onStarted: onStarted, onPlayed: onPlayed)
        case .pocket:
            await pocket.enqueueReply(chunk, tag: tag, onStarted: onStarted, onPlayed: onPlayed)
        case .system, nil:
            await play(chunk, kind: .announcement, onStart: onStarted)
            onPlayed(UtterancePlayback(tag: tag, outcome: .complete))
        }
    }

    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        let streaming = currentStreamingEngine()
        setStreamingEngine(nil)
        switch streaming {
        case .bicycle: await bicycle.finishReply(onPlaybackFinished: onPlaybackFinished)
        case .pocket: await pocket.finishReply(onPlaybackFinished: onPlaybackFinished)
        case .system, nil:
            onPlaybackFinished()
        }
    }

    /// Only Bicycle reports its drained moment apart from its finish.
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                     onDrained: @escaping @Sendable () -> Void) async {
        let streaming = currentStreamingEngine()
        setStreamingEngine(nil)
        setDrainingEngine(streaming)
        switch streaming {
        case .bicycle: await bicycle.finishReply(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained)
        case .pocket: await pocket.finishReply(onPlaybackFinished: onPlaybackFinished, onDrained: onDrained)
        case .system, nil:
            onDrained()
            onPlaybackFinished()
        }
    }

    /// Cancels every player: each is a no-op when it was not speaking.
    func cancelCurrent() async {
        setStreamingEngine(nil)
        await system.cancelCurrent()
        await pocket.cancelCurrent()
        await bicycle.cancelCurrent()
    }

    /// Bicycle keeps playing held buffers until told; the pipeline reset reaches `cancelCurrent` late.
    func resetReplyPlayback() { system.resetReplyPlayback() }

    var lastDrainWasCertain: Bool {
        lock.lock()
        let engine = drainingEngine
        lock.unlock()
        return engine == .bicycle ? bicycle.lastDrainWasCertain : true
    }

    var playedReplySeconds: Double? {
        // Input can close before playback drains, clearing streamingEngine; ask the players that own the counters.
        bicycle.playedReplySeconds ?? pocket.playedReplySeconds ?? system.playedReplySeconds
    }

    func silenceNow() {
        bicycle.silenceNow()
    }

    private func reportOnce(_ flag: inout Bool, _ message: String, fromCloud: Bool) {
        lock.lock()
        let alreadyReported = flag
        flag = true
        let callback = onFallback
        lock.unlock()
        guard !alreadyReported else { return }
        let report = "[canvas voice] \(message)\n"
        FileHandle.standardError.write(Data(report.utf8))
        Telemetry.shared.ttsFellBackToSystemVoice(fromCloud: fromCloud)
        callback?(message)
    }
}


// MARK: - CurrentStateReading

/// Nothing throws or waits forever: each command has an idle timeout, and a failed piece is simply absent.
struct ShellCurrentStateReader: CurrentStateReading {

    let repoPath: String

    static let commitCount = 20

    func read() async -> CurrentState? {
        let path = repoPath
        // Detached: four child processes and a file read, run while the pipeline is built.
        return await Task.detached(priority: .utility) { () -> CurrentState? in
            guard let git = Self.locate("git"),
                  let branch = Self.line(Self.run(git, ["-C", path, "rev-parse", "--abbrev-ref", "HEAD"]))
            else {
                AppModel.trace("current state absent — no git or not a repository at \(path)")
                return nil
            }

            let subjects = (Self.run(git, ["-C", path, "log", "-\(Self.commitCount)", "--format=%s"]) ?? "")
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

            let pullRequestResult = Self.openPullRequests(at: path)
            let state = CurrentState(
                branch: branch,
                tickets: CurrentState.tickets(in: subjects),
                pullRequests: pullRequestResult.pullRequests,
                pullRequestsAvailable: pullRequestResult.available,
                whereTheCodeIs: Self.handoverSection(at: path)
            )
            AppModel.trace("current state read: branch \(state.branch), "
                           + "\(state.tickets.count) ticket(s), \(state.pullRequests.count) open PR(s), "
                           + "handover \(state.whereTheCodeIs == nil ? "absent" : "present")")
            return state
        }.value
    }

    /// A failed `gh` query is unavailable context, not an empty repository.
    private static func openPullRequests(at path: String) -> (pullRequests: [CurrentState.PullRequest], available: Bool) {
        guard let gh = locate("gh"),
              let json = run(gh, ["pr", "list", "--state", "open",
                                  "--json", "number,title,headRefName", "--limit", "20"],
                             currentDirectory: path),
              let data = json.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return ([], false) }
        return (rows.compactMap { row in
            guard let number = row["number"] as? Int,
                  let title = row["title"] as? String,
                  let head = row["headRefName"] as? String else { return nil }
            return CurrentState.PullRequest(number: number, title: title, headRefName: head)
        }, true)
    }

    private static func handoverSection(at path: String) -> String? {
        let docs = URL(fileURLWithPath: path).appendingPathComponent("docs")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: docs.path),
              let newest = CurrentState.newestHandover(among: names)
        else { return nil }
        guard let markdown = try? String(contentsOf: docs.appendingPathComponent(newest), encoding: .utf8)
        else { return nil }
        return CurrentState.whereTheCodeIs(inHandover: markdown)
    }

    // MARK: - The shell

    /// A GUI app inherits a thin `PATH`, so the usual places are tried by hand.
    static func locate(_ name: String) -> String? {
        ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)", "/bin/\(name)"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `nil` on any failure, non-zero exit included; stderr is not context.
    private static func run(_ binary: String, _ args: [String],
                            currentDirectory: String? = nil) -> String? {
        guard let output = try? ProcessRunner.run(
            binary: binary, args: args,
            idleTimeout: CurrentState.defaultTimeoutSeconds, readerGrace: 0.2,
            label: "currentstate",
            currentDirectory: currentDirectory.map { URL(fileURLWithPath: $0) }
        ), output.status == 0 else { return nil }
        let text = String(decoding: output.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func line(_ text: String?) -> String? {
        guard let first = text?.components(separatedBy: "\n").first?
            .trimmingCharacters(in: .whitespaces), !first.isEmpty else { return nil }
        return first
    }
}


/// Here because `CanvasCore` does not import FluidAudio.
extension TTSPlacementChoice {
    var fluidPlacement: PocketTtsModelPlacement {
        switch self {
        case .gpu: return .gpu
        case .neuralEngine: return .ane
        case .neuralEngineResident: return .aneState
        }
    }
}

/// The deep read on the board's stronger route, else the authoring route, else the voice route.
enum LiveSourceDeepReadCall {
    static let maxOutputTokens = 6_000

    /// `purpose` names the call on the strong route; nil keeps the collaboration default.
    static func make(tuning: VoiceTuningSettings = AppSettings.current, board: Board? = nil,
                     purpose: String? = nil)
        async -> (model: String, call: SourceDeepRead.Call)? {
        if case let .route(strong) = await AppRoutes.authoringRepairRoute(for: board) {
            let effort = CollaborationHTTPModel.lowestEffort(model: strong.model, wire: strong.credential.wireFormat)
            let model = CollaborationHTTPModel(client: URLSessionHTTPClient(), route: {
                CollaborationHTTPModel.Route(credential: strong.credential, model: strong.model,
                                             authorize: strong.authorize, effort: effort)
            })
            let strongName = "\(strong.route)/\(strong.model)"
            AppModel.trace("deep read route lane=strong \(strongName) effort=\(effort ?? "default")"
                           + (purpose.map { " purpose=\($0)" } ?? ""))
            let call: SourceDeepRead.Call = { instructions, message in
                do {
                    let messages = [ConversationMessage(role: .user, text: message)]
                    if let purpose {
                        return try await ModelTrace.$purpose.withValue(purpose) {
                            try await model.answer(system: instructions, messages: messages)
                        }
                    }
                    return try await model.answer(system: instructions, messages: messages)
                } catch {
                    if error is CancellationError || Task.isCancelled { throw error }
                    guard let fallback = await authorLane(tuning: tuning) else { throw error }
                    AppModel.trace("deep read strong route failed route=\(strongName) "
                                   + "error=\(String(describing: error).prefix(160)) — falling back to \(fallback.model)")
                    return try await fallback.call(instructions, message)
                }
            }
            return (strongName, call)
        }
        return await authorLane(tuning: tuning)
    }

    private static func authorLane(tuning: VoiceTuningSettings)
        async -> (model: String, call: SourceDeepRead.Call)? {
        var route: ClassifierRoute?
        var sender: any VoiceStreaming = URLSessionSender()
        var lane: ClassifierRoute.Lane = .authoring
        if let credential = AppRoutes.authoringCredential(tuning: tuning),
           let authoring = try? ClassifierRoute.authoring(settings: tuning, credential: credential) {
            route = authoring
            sender = credential.kind == .chatGPTSubscription ? ChatGPTAuthorizedSender() : URLSessionSender()
        } else if let voice = await LivePastePlanCall.voiceLane(tuning, repoPath: nil),
                  let voiceRoute = try? ClassifierRoute.voice(settings: tuning, credential: voice.credential) {
            route = voiceRoute
            sender = voice.sender
            lane = .voice
        }
        guard let route else { return nil }
        let model = String(describing: route).replacingOccurrences(of: " ", with: "_").prefix(80)
        AppModel.trace("deep read route lane=\(lane == .authoring ? "authoring" : "voice") \(route)"
                       + (tuning.usesBicycleVoice ? " quality=flag cloud route model used as is" : ""))
        let callSender = sender
        let callLane = lane
        let call: SourceDeepRead.Call = { instructions, message in
            try await ClassifierCall.textAndStop(
                instructions: instructions, message: message, sender: callSender, route: route,
                name: "sourceDeepRead", lane: callLane,
                component: "presentation_skills.deep_read", purpose: "deep_read",
                maxTokens: maxOutputTokens, temperature: 0).text
        }
        return (String(model), call)
    }
}

/// The last stage capture start reached, for the call-start watchdog's log line.
enum CaptureStartStage {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var value = "not_started"

    static func set(_ stage: String) {
        lock.lock(); value = stage; lock.unlock()
    }

    static var current: String {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
