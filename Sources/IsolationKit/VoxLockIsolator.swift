import Foundation

/// Output is delayed by exactly 384 samples in every state, so switching to isolation neither
/// repeats nor skips audio. The new stream is warmed on the last 30 s, since a cold start
/// mid-speech can mute the person.
public final class VoxLockIsolator: @unchecked Sendable {
    public enum State: String, Sendable {
        case loading
        case learning
        case warming
        case isolating
        case failed
    }

    public struct Stats: Sendable {
        public var state: State
        public var chunks: Int
        public var isolatedChunks: Int
        public var meanMs: Double
        public var p95Ms: Double
        public var maxMs: Double
        public var audioMs: Double
        public var runs: Int
        public var frames: Int
        public var inputEnergy: Double
        public var outputEnergy: Double
        public var learnedFrames: Int
        public var backlogSeconds: Double

        public var realTimeFactor: Double {
            guard isolatedChunks > 0, audioMs > 0 else { return 0 }
            return meanMs * Double(isolatedChunks) / audioMs
        }

        public var removedDB: Double {
            guard inputEnergy > 0 else { return 0 }
            return 10 * log10(inputEnergy / max(outputEnergy, 1e-12))
        }
    }

    public struct InputDevice: Sendable {
        public let uid: String?
        public let name: String?
        public init(uid: String?, name: String?) { self.uid = uid; self.name = name }
    }

    public static let deliveryDelaySamples = 384
    public static var algorithmicDelayMs: Double { Double(deliveryDelaySamples) / 16 }
    static let warmSamples = 480_000
    static let fadeSamples = 160
    /// Live-chunk-sized slices: 100-frame slices took seconds each on a loaded M1 and tripped the no-progress check.
    static let warmSliceSamples = 4096
    static let warmNoProgressSeconds: Double = 5
    /// Allows a real-time factor up to about 0.57 before giving up.
    static let warmExtraSeconds: Double = 10
    static let historyLimit = warmSamples + 64_000

    public let threads: Int
    private let store: VoiceSampleStore
    private let device: InputDevice
    private let log: @Sendable (String) -> Void
    private let onFailure: @Sendable (String) -> Void
    private let worker = DispatchQueue(label: "canvas.voxlock.warm", qos: .userInitiated)

    private let lock = NSLock()
    // Guarded by `lock`.
    private var state: State = .loading
    private var models: VoxLockModels?
    private var history: [Float] = []
    private var historyBase = 0
    private var totalIn = 0
    private var catchUp: [[Float]] = []
    private var collector = VoiceSampleCollector()
    private var stopped = false
    private var failureReported = false
    private var warmStarted: UInt64 = 0
    private var warmAllowanceSeconds: Double = 0
    private var warmProgress: UInt64 = 0
    private var warmStep = "starting"
    private var windowTimes: [Double] = []
    private var windowChunks = 0
    private var windowAudioMs = 0.0
    private var windowRuns = 0
    private var windowFrames = 0
    private var windowIn = 0.0
    private var windowOut = 0.0

    // Owned by the echo queue once `state == .isolating`; before that by the warm-up worker, handed over under `lock`.
    private var stream: VoxLockStream?
    private var streamOut: [Float] = []
    private var streamOutBase = 0
    private var fadeStart: Int?

    public init(
        threads: Int,
        store: VoiceSampleStore = .shared,
        device: InputDevice,
        log: @escaping @Sendable (String) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.threads = threads
        self.store = store
        self.device = device
        self.log = log
        self.onFailure = onFailure
        worker.async { [self] in load() }
    }

    public var currentState: State {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    public var diagnostics: (state: String, backlogSeconds: Double, step: String) {
        lock.lock(); defer { lock.unlock() }
        return (state.rawValue, Double(catchUp.reduce(0) { $0 + $1.count }) / 16_000, warmStep)
    }

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private func load() {
        let saved = store.load()
        let cached = VoxLockModelCache.isLoaded(threads: threads)
        let loaded: VoxLockModels
        do {
            loaded = try VoxLockModelCache.models(threads: threads)
        } catch {
            fail("could not load its models: \(error.localizedDescription)")
            return
        }
        let source = saved.map { $0.info.source == .recorded ? "recorded" : "automatic" } ?? "none"
        var line = "[canvas voice] voice isolation: model load "
        line += cached ? "cached" : String(format: "%.0f ms", loaded.loadMilliseconds)
        line += ", sample=\(source)"
        if let info = saved?.info {
            line += " (\(ISO8601DateFormatter().string(from: info.date)), "
                + "\(info.inputDeviceName ?? "unknown device"))"
        }
        line += String(format: ", algorithmic delay %.0f ms (%d samples held, chunks delivered whole)",
                       Self.algorithmicDelayMs, Self.deliveryDelaySamples)
        line += ", threads=\(threads), \(VoxLockModels.precision)"
        log(line)
        if saved?.info.recoveredWithoutInfo == true {
            log("[canvas voice] voice isolation: \(store.folder.path)/voice-sample.json is missing or unreadable; "
                + "using voice-sample.wav as a recording, and a learned sample will not replace it")
        }
        if let info = saved?.info, let uid = info.inputDeviceUID, let now = device.uid, uid != now {
            log("[canvas voice] voice isolation: the input device (\(device.name ?? now)) is not the one "
                + "the voice sample was made with (\(info.inputDeviceName ?? uid))")
        }

        lock.lock()
        models = loaded
        guard state == .loading else { lock.unlock(); return }
        if let saved {
            startWarmUp(sample: saved.samples, source: saved.info.source, isNew: false)
        } else {
            state = .learning
            lock.unlock()
            log("[canvas voice] voice isolation: no voice sample yet; passing audio through and "
                + "learning one from 3 s of speech while Bicycle is not talking")
            return
        }
        lock.unlock()
    }

    /// `replyPlaying`: not used to learn the person's voice.
    public func process(_ chunk: [Float], replyPlaying: Bool) -> [Float] {
        let began = DispatchTime.now().uptimeNanoseconds
        let n = chunk.count
        lock.lock()
        let start = totalIn
        history += chunk
        totalIn += n
        if history.count > Self.historyLimit + 64_000 {
            let drop = history.count - Self.historyLimit
            history.removeFirst(drop)
            historyBase += drop
        }
        var current = state
        var stall: String?
        let wrongSize = n % VoxLockStream.hop != 0 && current != .failed
        if current == .warming {
            let now = DispatchTime.now().uptimeNanoseconds
            let total = Double(now &- warmStarted) / 1e9
            let idle = Double(now &- warmProgress) / 1e9
            let backlog = Double(catchUp.reduce(0) { $0 + $1.count }) / 16_000
            if idle > Self.warmNoProgressSeconds {
                stall = String(format: "warm-up made no progress for %.1f s while %@ (%.1f s of audio waiting)",
                               idle, warmStep, backlog)
            } else if total > warmAllowanceSeconds {
                stall = String(format: "warm-up did not catch up within %.0f s while %@ (%.1f s of audio still waiting)",
                               warmAllowanceSeconds, warmStep, backlog)
            }
        }
        switch current {
        case .learning:
            if replyPlaying {
                collector.breakContinuity()
            } else if let sample = collector.feed(chunk) {
                startWarmUp(sample: sample, source: .automatic, isNew: true)
            }
        case .warming:
            if !stopped { catchUp.append(chunk) }
        case .loading, .isolating, .failed:
            break
        }
        lock.unlock()
        if wrongSize {
            // The 384-sample hold holds only for whole hops; any other size drifts the delivered audio.
            fail("stopped: a \(n)-sample chunk is not a whole number of 128-sample hops")
            current = .failed
        } else if let stall {
            fail("stopped: \(stall)")
            current = .failed
        }

        var runCounts = (runs: 0, frames: 0)
        if current == .isolating, let stream {
            do {
                let y = try stream.push(chunk)
                if streamOut.isEmpty { streamOutBase = start + n - stream.heldSamples - y.count }
                streamOut += y
                runCounts = stream.takeRunCounts()
            } catch {
                fail("stopped on a run error: \(error.localizedDescription)")
            }
        }

        let out = deliver(from: start - Self.deliveryDelaySamples, count: n, isolating: current == .isolating)
        let spent = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1e6

        var inE = 0.0, outE = 0.0
        for s in chunk { inE += Double(s) * Double(s) }
        for s in out { outE += Double(s) * Double(s) }
        lock.lock()
        windowChunks += 1
        windowIn += inE
        windowOut += outE
        if current == .isolating {
            windowTimes.append(spent)
            windowAudioMs += Double(n) / 16
            windowRuns += runCounts.runs
            windowFrames += runCounts.frames
        }
        lock.unlock()
        return out
    }

    private func deliver(from: Int, count: Int, isolating: Bool) -> [Float] {
        lock.lock()
        let base = historyBase
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let pos = from + i
            if pos >= base, pos - base < history.count { out[i] = history[pos - base] }
        }
        lock.unlock()
        guard isolating else { return out }
        if fadeStart == nil { fadeStart = from }
        let fade = fadeStart ?? from
        for i in 0..<count {
            let pos = from + i
            let at = pos - streamOutBase
            guard at >= 0, at < streamOut.count else { continue }
            let y = streamOut[at]
            if pos < fade + Self.fadeSamples {
                let r = Float(pos - fade + 1) / Float(Self.fadeSamples)
                out[i] = r * y + (1 - r) * out[i]
            } else {
                out[i] = y
            }
        }
        let drop = min(max(0, from + count - streamOutBase), streamOut.count)
        streamOut.removeFirst(drop)
        streamOutBase += drop
        return out
    }

    /// Called under `lock`.
    private func startWarmUp(sample: [Float], source: VoiceSampleStore.Source, isNew: Bool) {
        guard let models else { return }
        state = .warming
        catchUp = []
        let warm = Array(history.suffix(Self.warmSamples))
        let warmBase = totalIn - warm.count
        warmStarted = DispatchTime.now().uptimeNanoseconds
        warmProgress = warmStarted
        warmStep = "starting"
        warmAllowanceSeconds = Double(warm.count) / 16_000 + Self.warmExtraSeconds
        worker.async { [self] in
            warmUp(models: models, sample: sample, source: source, isNew: isNew, warm: warm, warmBase: warmBase)
        }
    }

    private func warmUp(
        models: VoxLockModels, sample: [Float], source: VoiceSampleStore.Source, isNew: Bool,
        warm: [Float], warmBase: Int
    ) {
        let began = DispatchTime.now().uptimeNanoseconds
        guard let fitted = VoiceSampleSelection.fit(sample) else {
            fail("the voice sample is shorter than 3 s")
            return
        }
        if isNew {
            guard warmingAndProgressed("saving the learned sample") else { return }
            saveLearned(sample)
        }
        guard warmingAndProgressed("enrolling the voice sample") else { return }
        let newStream: VoxLockStream
        var output: [Float]
        let enrolMs: Double
        do {
            let t = DispatchTime.now().uptimeNanoseconds
            let voice = try models.enroll(fitted)
            enrolMs = Double(DispatchTime.now().uptimeNanoseconds &- t) / 1e6
            newStream = try VoxLockStream(models: models, voice: voice)
            output = []
            var at = 0
            while at < warm.count {
                guard warmingAndProgressed(String(
                    format: "warming on %.1f of %.1f s", Double(at) / 16_000, Double(warm.count) / 16_000))
                else { return }
                let end = min(warm.count, at + Self.warmSliceSamples)
                output += try newStream.push(Array(warm[at..<end]))
                at = end
            }
        } catch {
            fail("could not start: \(error.localizedDescription)")
            return
        }
        var caughtUp = 0
        while true {
            lock.lock()
            if stopped || state != .warming { lock.unlock(); return }
            if catchUp.isEmpty {
                // The stream's output lines up with its input, which began at `warmBase`.
                streamOutBase = warmBase + newStream.samplesOut - output.count
                streamOut = output
                fadeStart = nil
                stream = newStream
                _ = newStream.takeRunCounts()
                state = .isolating
                lock.unlock()
                break
            }
            let pending = catchUp
            catchUp = []
            lock.unlock()
            do {
                for chunk in pending {
                    guard warmingAndProgressed(String(
                        format: "catching up (%.1f s caught up)", Double(caughtUp) / 16_000)) else { return }
                    output += try newStream.push(chunk)
                    caughtUp += chunk.count
                }
                if output.count > 2 * 4096 + Self.deliveryDelaySamples {
                    output.removeFirst(output.count - (2 * 4096 + Self.deliveryDelaySamples))
                }
            } catch {
                fail("could not start: \(error.localizedDescription)")
                return
            }
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds &- began) / 1e9
        log(String(
            format: "[canvas voice] voice isolation on: sample=%@ enrol %.0f ms, warm-up %.1f s of audio "
                + "plus %.1f s caught up, in %.1f s; crossfade %d samples",
            source == .recorded ? "recorded" : "automatic", enrolMs,
            Double(warm.count) / 16_000, Double(caughtUp) / 16_000, seconds, Self.fadeSamples))
    }

    private func saveLearned(_ sample: [Float]) {
        let info = VoiceSampleStore.Info(
            source: .automatic, date: Date(), inputDeviceUID: device.uid,
            inputDeviceName: device.name, seconds: Double(sample.count) / 16_000)
        do {
            if try store.save(sample, info: info) {
                log("[canvas voice] voice isolation: learned the voice sample automatically "
                    + "(3.0 s from \(device.name ?? "unknown device")); saved to \(store.folder.path)")
            } else if store.info()?.recoveredWithoutInfo == true {
                log("[canvas voice] voice isolation: learned a sample for this conversation; not saved, "
                    + "because voice-sample.wav exists without a readable voice-sample.json and is kept")
            } else {
                log("[canvas voice] voice isolation: learned a sample for this conversation; "
                    + "the recorded sample on disk is kept")
            }
        } catch {
            log("[canvas voice] voice isolation: could not save the learned sample: \(error.localizedDescription)")
        }
    }

    private func warmingAndProgressed(_ step: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        warmProgress = DispatchTime.now().uptimeNanoseconds
        warmStep = step
        return !stopped && state == .warming
    }

    private func fail(_ reason: String) {
        lock.lock()
        // A stopped isolator's conversation has ended; later failures are not reported.
        if stopped {
            state = .failed
            stream = nil
            lock.unlock()
            return
        }
        state = .failed
        stream = nil
        let report = !failureReported
        failureReported = true
        lock.unlock()
        if report { onFailure(reason) }
    }

    public func takeStats() -> Stats {
        lock.lock(); defer { lock.unlock() }
        let sorted = windowTimes.sorted()
        let mean = sorted.isEmpty ? 0 : sorted.reduce(0, +) / Double(sorted.count)
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let stats = Stats(
            state: state, chunks: windowChunks, isolatedChunks: sorted.count, meanMs: mean, p95Ms: p95,
            maxMs: sorted.last ?? 0, audioMs: windowAudioMs, runs: windowRuns, frames: windowFrames,
            inputEnergy: windowIn, outputEnergy: windowOut, learnedFrames: collector.voicedFrames,
            backlogSeconds: Double(catchUp.reduce(0) { $0 + $1.count }) / 16_000)
        windowTimes = []
        windowChunks = 0
        windowAudioMs = 0
        windowRuns = 0
        windowFrames = 0
        windowIn = 0
        windowOut = 0
        return stats
    }
}

/// Kept for the process: session creation is the slow part.
public enum VoxLockModelCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded: [Int: VoxLockModels] = [:]

    public static func isLoaded(threads: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return loaded[threads] != nil
    }

    @discardableResult
    public static func release() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let had = !loaded.isEmpty
        loaded.removeAll()
        return had
    }

    public static func models(threads: Int) throws -> VoxLockModels {
        lock.lock(); defer { lock.unlock() }
        if let models = loaded[threads] { return models }
        let models = try VoxLockModels(threads: threads)
        loaded[threads] = models
        return models
    }
}
