#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// The tracks a per-call audio recording writes (`MicAudioRecording`).
public enum MicAudioTrack: String, Sendable, CaseIterable {
    /// The microphone tap, converted to 16 kHz mono, before any processing.
    case micRaw = "1-mic-raw"
    /// The far end as the canceller was handed it, one chunk per mic chunk.
    case reference = "2-reference"
    /// After the canceller (LocalVQE, or Apple's voice processing).
    case afterCanceller = "3-after-localvqe"
    /// The PCM bytes sent to the recogniser's socket.
    case toASR = "4-to-asr"
}

/// Every method must return at once: callers are on the audio path.
public protocol MicAudioRecording: AnyObject, Sendable {
    func append(_ track: MicAudioTrack, samples: [Float])
    func append(_ track: MicAudioTrack, pcm16: Data)
    func event(_ kind: String, _ fields: [(String, String)])
    func finish()
}

/// Microphone chain diagnostics, tap to ASR socket: per-stage summaries and `mic lag` every 2 s, `mic cpu` every 10 s,
/// never per frame, via `Trace.line`. Sample counts are 16 kHz mono (16 samples = 1 ms).
public enum MicChainDiag {
    private static let rate = 16_000.0
    private static let tickSeconds = 2.0
    private static let cpuEveryTicks = 5
    /// Gap between capture and the recogniser past which `mic lag` says WARN.
    private static let warnGapSeconds = 1.0

    private struct Window {
        var tapCallbacks = 0
        var tapSamples = 0
        var tapConvertMs = 0.0
        var tapConvertMaxMs = 0.0
        var tapMaxGapMs = 0.0
        var tapDropped = 0

        var echoChunksIn = 0
        var queueWaitSumMs = 0.0
        var queueWaitMaxMs = 0.0

        var refChunks = 0
        var refWaitSumMs = 0.0
        var refWaitMaxMs = 0.0
        var refHeldChunks = 0
        var refForcedChunks = 0
        var refHops = 0
        var refRenderedHops = 0
        var refMissingHops = 0

        var lvqeChunks = 0
        var lvqeSamples = 0
        var lvqeMs = 0.0
        var lvqeMaxMs = 0.0
        var lvqeMicEnergy = 0.0
        var lvqeOutEnergy = 0.0
        var lvqeEchoChunks = 0

        var voxChunks = 0
        var voxSamples = 0
        var voxMs = 0.0
        var voxMaxMs = 0.0

        var delivered = 0
        var pipeYielded = 0
        var pipeDropped = 0
        var pipeEmitted = 0

        var asrIn = 0
        var asrDone = 0
        var asrCalls = 0
        var asrMs = 0.0
        var asrMaxMs = 0.0
        var asrFailures = 0

        var sockSends = 0
        var sockBytes = 0
        var sockMs = 0.0
        var sockMaxMs = 0.0
        var sockFailures = 0
    }

    private struct Totals {
        var tap = 0
        var echoEnqueued = 0
        var echoArrived = 0
        var held = 0
        var delivered = 0
        var pipeYielded = 0
        var pipeDropped = 0
        var pipeEmitted = 0
        var asrIn = 0
        var asrDone = 0
        var sockSamples = 0
        var sockBytes = 0
        var fluxAudioEnd = 0.0
        var guardDropped = 0
    }

    private struct State {
        var live = false
        var startUptime: UInt64 = 0
        var lastTapUptime: UInt64 = 0
        var lastTickUptime: UInt64 = 0
        var window = Window()
        var totals = Totals()
        var ticks = 0
        var lastCPU = 0.0
        var lastCPUUptime: UInt64 = 0
        var notes: [String] = []
        var notesLogged = false
        var qos: [String: String] = [:]
        var lastVoxState = "none"
        var lastVoxBacklog = 0.0
        var lastVoxStep = ""
        var referenceProbe: (@Sendable () -> Int)?
        var isolatorProbe: (@Sendable () -> (state: String, backlogSeconds: Double, step: String))?
        var recorder: (any MicAudioRecording)?
        #if os(macOS)
        var timer: DispatchSourceTimer?
        #endif
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = State()
    #if os(macOS)
    private static let queue = DispatchQueue(label: "canvas.micdiag", qos: .utility)
    #endif

    private static func now() -> UInt64 { uptimeNanoseconds() }
    private static func ms(_ nanos: UInt64) -> Double { Double(nanos) / 1e6 }

    // MARK: Call lifetime

    /// `recorder` receives audio until `end()`.
    public static func begin(chain: String, recorder: (any MicAudioRecording)?) {
        #if os(macOS)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        #endif
        lock.lock()
        #if os(macOS)
        let old = state.timer
        #endif
        let notes = state.notes
        state = State()
        state.notes = notes
        state.live = true
        state.startUptime = now()
        state.lastTickUptime = state.startUptime
        state.lastCPU = processCPUSeconds()
        state.lastCPUUptime = state.startUptime
        state.recorder = recorder
        #if os(macOS)
        state.timer = timer
        #endif
        lock.unlock()
        #if os(macOS)
        old?.cancel()
        #endif
        Trace.line("mic chain \(chain)")
        #if os(macOS)
        timer.schedule(deadline: .now() + tickSeconds, repeating: tickSeconds)
        timer.setEventHandler { tick(final: false) }
        timer.resume()
        #endif
        // Off the Mac there is no 2 s timer: only `end()`'s final summary.
    }

    public static func end() {
        lock.lock()
        guard state.live else { lock.unlock(); return }
        #if os(macOS)
        let timer = state.timer
        state.timer = nil
        #endif
        lock.unlock()
        #if os(macOS)
        timer?.cancel()
        queue.sync { tick(final: true) }
        #else
        tick(final: true)
        #endif
        lock.lock()
        state.live = false
        let recorder = state.recorder
        state.recorder = nil
        state.referenceProbe = nil
        state.isolatorProbe = nil
        state.notes = []
        lock.unlock()
        recorder?.finish()
    }

    /// A configuration fact from a stage set up outside the mic. Logged once, on the first tick.
    public static func note(_ text: String) {
        lock.lock()
        if !state.notes.contains(text) { state.notes.append(text) }
        state.notesLogged = false
        lock.unlock()
    }

    /// Recorded once per stage.
    public static func noteQoS(stage: String) {
        #if os(macOS)
        let name = qosName(qos_class_self())
        #else
        let name = "unspecified"
        #endif
        lock.lock()
        if state.live, state.qos[stage] == nil { state.qos[stage] = name }
        lock.unlock()
    }

    /// Read on each tick. Reference samples are 16 kHz.
    public static func setProbes(
        reference: (@Sendable () -> Int)?,
        isolator: (@Sendable () -> (state: String, backlogSeconds: Double, step: String))?
    ) {
        lock.lock()
        state.referenceProbe = reference
        state.isolatorProbe = isolator
        lock.unlock()
    }

    // MARK: Recording

    public static var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return state.recorder != nil
    }

    public static func record(_ track: MicAudioTrack, samples: [Float]) {
        lock.lock(); let recorder = state.recorder; lock.unlock()
        recorder?.append(track, samples: samples)
    }

    public static func record(_ track: MicAudioTrack, pcm16: Data) {
        lock.lock(); let recorder = state.recorder; lock.unlock()
        recorder?.append(track, pcm16: pcm16)
    }

    /// Does nothing when no recording runs.
    public static func event(_ kind: String, _ fields: [(String, String)]) {
        lock.lock(); let recorder = state.recorder; lock.unlock()
        recorder?.event(kind, fields)
    }

    // MARK: Stages

    /// `convertMs`: from the callback to the end of conversion.
    public static func tap(samples: Int, convertMs: Double) {
        let t = now()
        lock.lock()
        guard state.live else { lock.unlock(); return }
        if state.lastTapUptime != 0 {
            state.window.tapMaxGapMs = max(state.window.tapMaxGapMs, ms(t &- state.lastTapUptime))
        }
        state.lastTapUptime = t
        state.window.tapCallbacks += 1
        state.window.tapSamples += samples
        state.window.tapConvertMs += convertMs
        state.window.tapConvertMaxMs = max(state.window.tapConvertMaxMs, convertMs)
        state.totals.tap += samples
        lock.unlock()
    }

    /// A tap buffer that did not become audio (format change, conversion).
    public static func tapDropped() {
        lock.lock(); state.window.tapDropped += 1; lock.unlock()
    }

    public static func echoEnqueued(samples: Int) {
        lock.lock(); state.totals.echoEnqueued += samples; lock.unlock()
    }

    /// New chunks reached the echo queue `waitMs` after their tap callback.
    public static func echoArrived(chunks: Int, samples: Int, waitMs: Double) {
        lock.lock()
        state.totals.echoArrived += samples
        state.window.echoChunksIn += chunks
        state.window.queueWaitSumMs += waitMs * Double(chunks)
        state.window.queueWaitMaxMs = max(state.window.queueWaitMaxMs, waitMs)
        lock.unlock()
    }

    /// `waitMs`: echo queue to processed. `held`: waited for a late reference. `forced`: hit the hold limit.
    /// `missingHops`: hops with no rendered far end while a reply was in flight.
    public static func reference(
        waitMs: Double, held: Bool, forced: Bool, hops: Int, renderedHops: Int, missingHops: Int
    ) {
        lock.lock()
        state.window.refChunks += 1
        state.window.refWaitSumMs += waitMs
        state.window.refWaitMaxMs = max(state.window.refWaitMaxMs, waitMs)
        if held { state.window.refHeldChunks += 1 }
        if forced { state.window.refForcedChunks += 1 }
        state.window.refHops += hops
        state.window.refRenderedHops += renderedHops
        state.window.refMissingHops += missingHops
        lock.unlock()
    }

    /// Samples waiting for a late reference, after a pass of the echo queue.
    public static func held(samples: Int) {
        lock.lock(); state.totals.held = samples; lock.unlock()
    }

    /// Energies are summed only for chunks with a non-silent far end (`echo`), for the ERLE.
    public static func localVQE(samples: Int, ms: Double, echo: Bool, micEnergy: Double, outEnergy: Double) {
        lock.lock()
        state.window.lvqeChunks += 1
        state.window.lvqeSamples += samples
        state.window.lvqeMs += ms
        state.window.lvqeMaxMs = max(state.window.lvqeMaxMs, ms)
        if echo {
            state.window.lvqeEchoChunks += 1
            state.window.lvqeMicEnergy += micEnergy
            state.window.lvqeOutEnergy += outEnergy
        }
        lock.unlock()
    }

    public static func voxLock(samples: Int, ms: Double) {
        lock.lock()
        state.window.voxChunks += 1
        state.window.voxSamples += samples
        state.window.voxMs += ms
        state.window.voxMaxMs = max(state.window.voxMaxMs, ms)
        lock.unlock()
    }

    public static func delivered(samples: Int) {
        lock.lock()
        state.window.delivered += samples
        state.totals.delivered += samples
        lock.unlock()
    }

    /// `dropped`: the buffer was full and the oldest chunk was discarded.
    public static func pipeYield(samples: Int, dropped: Bool) {
        lock.lock()
        state.window.pipeYielded += samples
        state.totals.pipeYielded += samples
        if dropped {
            state.window.pipeDropped += samples
            state.totals.pipeDropped += samples
        }
        lock.unlock()
    }

    public static func pipeEmitted(samples: Int) {
        lock.lock()
        state.window.pipeEmitted += samples
        state.totals.pipeEmitted += samples
        lock.unlock()
    }

    public static func asrIn(samples: Int) {
        lock.lock()
        state.window.asrIn += samples
        state.totals.asrIn += samples
        lock.unlock()
    }

    /// The recogniser's `append` returned for a chunk after `ms`.
    public static func asrDone(samples: Int, ms: Double, failed: Bool) {
        lock.lock()
        state.window.asrDone += samples
        state.totals.asrDone += samples
        state.window.asrCalls += 1
        state.window.asrMs += ms
        state.window.asrMaxMs = max(state.window.asrMaxMs, ms)
        if failed { state.window.asrFailures += 1 }
        lock.unlock()
    }

    /// `ms` is the await.
    public static func socketSent(bytes: Int, ms: Double, failed: Bool) {
        lock.lock()
        state.window.sockSends += 1
        state.window.sockMs += ms
        state.window.sockMaxMs = max(state.window.sockMaxMs, ms)
        if failed {
            state.window.sockFailures += 1
        } else {
            state.window.sockBytes += bytes
            state.totals.sockBytes += bytes
            state.totals.sockSamples += bytes / 2
        }
        lock.unlock()
    }

    /// The furthest `audio_end_s` the recogniser has reported.
    public static func fluxAudioEnd(_ seconds: Double) {
        lock.lock()
        state.totals.fluxAudioEnd = max(state.totals.fluxAudioEnd, seconds)
        lock.unlock()
    }

    /// The socket was replaced; its audio clock starts again.
    public static func socketReset() {
        lock.lock()
        state.totals.fluxAudioEnd = 0
        lock.unlock()
        Trace.line("mic stage=asr_send socket replaced; flux audio clock restarts at 0")
    }

    // MARK: Lag guard

    /// Samples the lag guard threw away instead of delivering late.
    public static func guardDropped(samples: Int) {
        lock.lock(); state.totals.guardDropped += samples; lock.unlock()
    }

    /// Captured audio not yet through `append`, excluding deliberate drops. 0 when no call is live.
    public static func lagSeconds() -> Double {
        lock.lock(); defer { lock.unlock() }
        // The first seconds include the socket's connect; no verdict then.
        guard state.live, now() &- state.startUptime > 5_000_000_000 else { return 0 }
        let t = state.totals
        return Double(t.tap - t.guardDropped - t.pipeDropped - t.asrDone) / rate
    }

    /// For the line the lag guard writes when it bypasses a stage.
    public static func snapshot() -> String {
        lock.lock()
        let w = state.window
        let t = state.totals
        lock.unlock()
        func mean(_ sum: Double, _ n: Int) -> Double { n > 0 ? sum / Double(n) : 0 }
        return String(
            format: "queue_wait_ms_mean=%.1f ref_wait_ms_mean=%.1f localvqe_ms_per_chunk=%.1f "
                + "voxlock_ms_per_chunk=%.1f asr_append_ms_mean=%.1f backlog_ms echo_queue=%.0f ref_wait=%.0f "
                + "pipe=%.0f graph=%.0f asr_send=%.0f",
            mean(w.queueWaitSumMs, w.echoChunksIn), mean(w.refWaitSumMs, w.refChunks),
            mean(w.lvqeMs, w.lvqeChunks), mean(w.voxMs, w.voxChunks), mean(w.asrMs, w.asrCalls),
            Double(max(0, t.echoEnqueued - t.echoArrived)) / 16, Double(t.held) / 16,
            Double(max(0, t.pipeYielded - t.pipeDropped - t.pipeEmitted)) / 16,
            Double(max(0, t.pipeEmitted - t.asrIn)) / 16, Double(max(0, t.asrIn - t.asrDone)) / 16)
    }

    // MARK: Lines

    /// stderr and the board log (channel `voice`): a Finder-launched app keeps no stderr.
    public static func stderrAndLog(_ line: String) {
        let text = line.hasSuffix("\n") ? line : line + "\n"
        FileHandle.standardError.write(Data(text.utf8))
        for single in text.split(separator: "\n") {
            Trace.forward(String(single) + "\n", channel: .voice)
        }
    }

    private static func tick(final: Bool) {
        let t = now()
        lock.lock()
        guard state.live else { lock.unlock(); return }
        let w = state.window
        state.window = Window()
        let totals = state.totals
        let wall = Double(t &- state.startUptime) / 1e9
        let span = Double(t &- state.lastTickUptime) / 1e9
        state.lastTickUptime = t
        state.ticks += 1
        let cpuDue = final || state.ticks % cpuEveryTicks == 0
        var cpuLine: String?
        if cpuDue {
            let cpu = processCPUSeconds()
            let cpuSpan = Double(t &- state.lastCPUUptime) / 1e9
            let used = cpu - state.lastCPU
            state.lastCPU = cpu
            state.lastCPUUptime = t
            var load = [Double](repeating: 0, count: 3)
            #if os(macOS)
            let loadOK = getloadavg(&load, 3) == 3
            let thermal = thermalName(ProcessInfo.processInfo.thermalState)
            #else
            let loadOK = false
            let thermal = "unknown"
            #endif
            let qos = state.qos.keys.sorted().map { "\($0)=\(state.qos[$0]!)" }.joined(separator: ",")
            cpuLine = String(
                format: "mic cpu window=%.1fs process_cpu_s=%.2f cores_used=%.2f load1=%@ thermal=%@ qos=%@",
                cpuSpan, used, cpuSpan > 0 ? used / cpuSpan : 0,
                loadOK ? String(format: "%.2f", load[0]) : "unknown",
                thermal, qos.isEmpty ? "none" : qos)
        }
        var notesLine: String?
        if !state.notesLogged, !state.notes.isEmpty {
            notesLine = "mic chain notes " + state.notes.joined(separator: "; ")
            state.notesLogged = true
        }
        let referenceProbe = state.referenceProbe
        let isolatorProbe = state.isolatorProbe
        lock.unlock()

        func sec(_ samples: Int) -> Double { Double(samples) / rate }
        func backlogMs(_ samples: Int) -> Double { Double(max(0, samples)) / 16 }
        func rtf(_ procMs: Double, _ samples: Int) -> Double {
            samples > 0 ? procMs / (sec(samples) * 1000) : 0
        }
        func mean(_ sum: Double, _ n: Int) -> Double { n > 0 ? sum / Double(n) : 0 }

        var lines: [String] = []
        if let notesLine { lines.append(notesLine) }

        lines.append(String(
            format: "mic stage=tap win_s=%.1f callbacks=%d in_s=%.2f convert_ms_mean=%.2f convert_ms_max=%.2f "
                + "max_gap_ms=%.0f dropped=%d",
            span, w.tapCallbacks, sec(w.tapSamples), mean(w.tapConvertMs, w.tapCallbacks), w.tapConvertMaxMs,
            w.tapMaxGapMs, w.tapDropped))

        let echoQueueBacklog = totals.echoEnqueued - totals.echoArrived
        let echoProcBacklog = totals.echoArrived - totals.held - totals.delivered - totals.guardDropped
        let echoPath = totals.echoEnqueued > 0
        if echoPath {
            lines.append(String(
                format: "mic stage=echo_queue chunks_in=%d wait_ms_mean=%.1f wait_ms_max=%.1f backlog_ms=%.0f",
                w.echoChunksIn, mean(w.queueWaitSumMs, w.echoChunksIn), w.queueWaitMaxMs,
                backlogMs(echoQueueBacklog)))
            let queued = referenceProbe?() ?? -1
            lines.append(String(
                format: "mic stage=ref_wait chunks=%d wait_ms_mean=%.1f wait_ms_max=%.1f held_chunks=%d "
                    + "forced_chunks=%d hops=%d rendered_hops=%d missing_hops=%d backlog_ms=%.0f "
                    + "reference_queued_ms=%@",
                w.refChunks, mean(w.refWaitSumMs, w.refChunks), w.refWaitMaxMs, w.refHeldChunks,
                w.refForcedChunks, w.refHops, w.refRenderedHops, w.refMissingHops, backlogMs(totals.held),
                queued < 0 ? "unknown" : String(format: "%.0f", Double(queued) / 16)))
            var lvqe = String(
                format: "mic stage=localvqe chunks=%d in_s=%.2f proc_ms=%.0f ms_per_chunk_mean=%.1f "
                    + "ms_per_chunk_max=%.1f rtf=%.2f backlog_ms=%.0f echo_chunks=%d",
                w.lvqeChunks, sec(w.lvqeSamples), w.lvqeMs, mean(w.lvqeMs, w.lvqeChunks), w.lvqeMaxMs,
                rtf(w.lvqeMs, w.lvqeSamples), backlogMs(echoProcBacklog), w.lvqeEchoChunks)
            if w.lvqeEchoChunks > 0, w.lvqeMicEnergy > 0 {
                lvqe += String(format: " erle_db=%.1f", 10 * log10(w.lvqeMicEnergy / max(w.lvqeOutEnergy, 1e-12)))
            } else {
                lvqe += " erle_db=none(no reply audio in window)"
            }
            lines.append(lvqe)
        }
        if let isolatorProbe {
            let probe = isolatorProbe()
            var vox = String(
                format: "mic stage=voxlock state=%@ chunks=%d in_s=%.2f proc_ms=%.0f ms_per_chunk_mean=%.1f "
                    + "ms_per_chunk_max=%.1f rtf=%.2f",
                probe.state, w.voxChunks, sec(w.voxSamples), w.voxMs, mean(w.voxMs, w.voxChunks), w.voxMaxMs,
                rtf(w.voxMs, w.voxSamples))
            if probe.state == "warming" {
                vox += String(format: " warm_backlog_s=%.1f warm_step=\"%@\"", probe.backlogSeconds, probe.step)
            }
            lines.append(vox)
        }

        let pipeBacklog = totals.pipeYielded - totals.pipeDropped - totals.pipeEmitted
        lines.append(String(
            format: "mic stage=pipe delivered_s=%.2f yielded_s=%.2f emitted_s=%.2f dropped_s=%.2f "
                + "dropped_total_s=%.2f backlog_ms=%.0f",
            sec(w.delivered), sec(w.pipeYielded), sec(w.pipeEmitted), sec(w.pipeDropped),
            sec(totals.pipeDropped), backlogMs(pipeBacklog)))

        let graphBacklog = totals.pipeEmitted - totals.asrIn
        let sendBacklog = totals.asrIn - totals.asrDone
        lines.append(String(
            format: "mic stage=asr_send in_s=%.2f done_s=%.2f append_ms_mean=%.1f append_ms_max=%.1f failures=%d "
                + "socket_sends=%d socket_bytes=%d socket_ms_mean=%.1f socket_ms_max=%.1f socket_failures=%d "
                + "sent_total_s=%.2f wall_s=%.1f graph_backlog_ms=%.0f send_backlog_ms=%.0f",
            sec(w.asrIn), sec(w.asrDone), mean(w.asrMs, w.asrCalls), w.asrMaxMs, w.asrFailures,
            w.sockSends, w.sockBytes, mean(w.sockMs, w.sockSends), w.sockMaxMs, w.sockFailures,
            sec(totals.sockSamples), wall, backlogMs(graphBacklog), backlogMs(sendBacklog)))

        // The lag line. "to ASR" is what the recogniser's append finished
        // with: the socket count when there is a socket, else the node count.
        let captured = sec(totals.tap)
        let toASR = totals.sockBytes > 0 ? sec(totals.sockSamples) : sec(totals.asrDone)
        let gap = captured - sec(totals.guardDropped) - sec(totals.pipeDropped) - toASR
        var backlogs: [(String, Double)] = [
            ("echo_queue", backlogMs(echoQueueBacklog)),
            ("ref_wait", backlogMs(totals.held)),
            ("localvqe+voxlock", backlogMs(echoProcBacklog)),
            ("pipe", backlogMs(pipeBacklog)),
            ("graph", backlogMs(graphBacklog)),
            ("asr_send", backlogMs(sendBacklog)),
        ]
        // Wall time the tap did not deliver: the device or engine is short.
        backlogs.append(("tap_shortfall", max(0, (wall - captured) * 1000)))
        let culprit = backlogs.max { $0.1 < $1.1 }!
        let backlogText = backlogs.map { String(format: "%@=%.0f", $0.0, $0.1) }.joined(separator: " ")
        var lag = String(
            format: "wall_s=%.1f captured_s=%.2f to_asr_s=%.2f gap_s=%.2f flux_audio_end_s=%.2f "
                + "pipe_dropped_s=%.2f guard_dropped_s=%.2f backlog_ms %@",
            wall, captured, toASR, gap, totals.fluxAudioEnd, sec(totals.pipeDropped),
            sec(totals.guardDropped), backlogText)
        if gap > warnGapSeconds {
            lag = "mic lag WARN " + lag + " culprit=\(culprit.0)"
        } else {
            lag = "mic lag ok " + lag
        }
        if final { lag += " final=true" }
        lines.append(lag)
        if let cpuLine { lines.append(cpuLine) }
        for line in lines { Trace.line(line) }
    }

    private static func processCPUSeconds() -> Double {
        #if os(macOS)
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
        #else
        return 0
        #endif
    }

    #if os(macOS)
    private static func qosName(_ qos: qos_class_t) -> String {
        switch qos {
        case QOS_CLASS_USER_INTERACTIVE: "user-interactive"
        case QOS_CLASS_USER_INITIATED: "user-initiated"
        case QOS_CLASS_DEFAULT: "default"
        case QOS_CLASS_UTILITY: "utility"
        case QOS_CLASS_BACKGROUND: "background"
        case QOS_CLASS_UNSPECIFIED: "unspecified"
        default: "0x\(String(qos.rawValue, radix: 16))"
        }
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
    #endif
}
