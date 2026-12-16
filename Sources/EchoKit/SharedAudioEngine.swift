import AVFoundation
import Base
import Foundation

/// One engine for the mic and every player: voice processing only cancels echo rendered by the same engine.
/// Observers get a `Change` synchronously when the engine stops or is replaced; they are called outside the lock.
public final class SharedAudioEngine: @unchecked Sendable {

    public enum Change: Sendable, Equatable {
        case configurationChanged
        case replaced
    }

    public struct ObservationToken: Hashable, Sendable {
        fileprivate let id: UUID
    }

    private let lock = NSLock()
    private let center: NotificationCenter
    private var current = AVAudioEngine()
    private var observers: [UUID: @Sendable (Change) -> Void] = [:]
    private var notificationObserver: NSObjectProtocol?

    public init(notificationCenter: NotificationCenter = .default) {
        center = notificationCenter
        watch(current)
    }

    deinit {
        if let notificationObserver { center.removeObserver(notificationObserver) }
    }

    /// Read it each time: `replace()` can retire it between replies.
    public var engine: AVAudioEngine {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Observers get `.replaced` after the swap. Old player nodes stay; each player makes a fresh node next reply.
    @discardableResult
    public func replace() -> AVAudioEngine {
        let fresh = AVAudioEngine()
        lock.lock()
        let old = current
        current = fresh
        lock.unlock()
        // Ids only: the old engine's properties wait on its engine lock, which a configuration change can hold.
        PlaybackDiag.log("shared-engine replace old=\(PlaybackDiag.id(old)) new=\(PlaybackDiag.id(fresh))")
        watch(fresh)
        Self.stopRetired(old)
        notify(.replaced)
        return fresh
    }

    /// Provisional; a normal stop takes a few milliseconds.
    public static let retiredStopWait: TimeInterval = 2

    private struct RetiredEngine: @unchecked Sendable { let engine: AVAudioEngine }

    /// A retired engine's `stop()` can hang; bounded so capture start does not wait forever. Never detach
    /// nodes from a retired engine: it can raise. On the main thread the caller does not wait.
    private static func stopRetired(_ old: AVAudioEngine) {
        let retired = RetiredEngine(engine: old)
        let id = PlaybackDiag.id(old)
        let done = DispatchSemaphore(value: 0)
        let gaveUp = RetiredStopState()
        let started = DispatchTime.now().uptimeNanoseconds
        let ms: @Sendable () -> Int = { Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000) }
        DispatchQueue.global(qos: .userInitiated).async {
            for case let node as AVAudioPlayerNode in retired.engine.attachedNodes where node.isPlaying {
                node.stop()
            }
            retired.engine.stop()
            if gaveUp.finish() {
                PlaybackDiag.log("shared-engine retired stop old=\(id) finished late ms=\(ms())")
            }
            done.signal()
        }
        let onMain = Thread.isMainThread
        if done.wait(timeout: .now() + (onMain ? 0 : retiredStopWait)) == .timedOut, gaveUp.giveUp() {
            PlaybackDiag.log(onMain
                ? "shared-engine retired stop old=\(id) not waited on the main thread; going on with the fresh engine"
                : "shared-engine retired stop old=\(id) blocked ms=\(ms()); going on with the fresh engine")
        } else {
            PlaybackDiag.log("shared-engine retired stop old=\(id) done ms=\(ms())")
        }
    }

    private final class RetiredStopState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var waiterGaveUp = false

        func finish() -> Bool {
            lock.lock(); defer { lock.unlock() }
            finished = true
            return waiterGaveUp
        }

        func giveUp() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return false }
            waiterGaveUp = true
            return true
        }
    }

    // MARK: - Capture setup gate
    // Apple accepts voice-processing changes only on a stopped engine, so a player must not start it
    // while the mic sets it up, and the mic waits for a player part-way through attaching.

    private let setupGate = NSCondition()
    private var captureSettingUp = false
    private var playersSettingUp = 0
    private static let setupWaitLimit: TimeInterval = 10

    public func whileCaptureSetsUp<T>(_ body: () throws -> T) rethrows -> T {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Date().addingTimeInterval(Self.setupWaitLimit)
        setupGate.lock()
        while captureSettingUp || playersSettingUp > 0 {
            if !setupGate.wait(until: deadline) { break }
        }
        captureSettingUp = true
        setupGate.unlock()
        let waited = Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000)
        if waited > 0 { PlaybackDiag.log("capture setup waited for a player ms=\(waited)") }
        PlaybackDiag.log("capture setup gate closed: players wait until the engine is set up")
        defer {
            setupGate.lock()
            captureSettingUp = false
            setupGate.broadcast()
            setupGate.unlock()
            PlaybackDiag.log("capture setup gate open")
        }
        return try body()
    }

    public func whilePlayerSetsUp<T>(_ who: String, _ body: () throws -> T) rethrows -> T {
        let started = DispatchTime.now().uptimeNanoseconds
        let deadline = Date().addingTimeInterval(Self.setupWaitLimit)
        setupGate.lock()
        let held = captureSettingUp
        while captureSettingUp {
            if !setupGate.wait(until: deadline) { break }
        }
        let timedOut = captureSettingUp
        playersSettingUp += 1
        setupGate.unlock()
        if held {
            let waited = Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000)
            PlaybackDiag.log("\(who) held for the capture engine setup ms=\(waited) timed_out=\(timedOut); "
                + "the line plays on the engine the microphone set up, without waiting for the call")
        }
        defer {
            setupGate.lock()
            playersSettingUp -= 1
            setupGate.broadcast()
            setupGate.unlock()
        }
        return try body()
    }

    public func observe(_ handler: @escaping @Sendable (Change) -> Void) -> ObservationToken {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return ObservationToken(id: id)
    }

    public func stopObserving(_ token: ObservationToken) {
        lock.lock()
        observers[token.id] = nil
        lock.unlock()
    }

    /// Checked before capture stops the engine, so ending capture does not cut a reply.
    public var isOutputPlaying: Bool {
        engine.attachedNodes.contains { ($0 as? AVAudioPlayerNode)?.isPlaying == true }
    }

    public func stopUnlessPlaying() {
        guard !isOutputPlaying else { return }
        engine.stop()
    }

    /// Notifications for a retired engine are ignored by identity too.
    private func watch(_ engine: AVAudioEngine) {
        let next = center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] note in
            if let self, let posted = note.object as? AVAudioEngine {
                let id = PlaybackDiag.id(posted)
                // No `isRunning` here: this path can hold the engine lock.
                PlaybackDiag.log("engine config-change engine=\(id) current=\(posted === self.engine)")
                PlaybackDiag.later(ms: 100) { [weak posted] in
                    PlaybackDiag.log("engine config-change +100ms engine=\(id) "
                        + "running=\(posted.map { String($0.isRunning) } ?? "released")")
                }
            }
            guard let self, let posted = note.object as? AVAudioEngine, posted === self.engine else { return }
            self.notify(.configurationChanged)
        }
        lock.lock()
        let previous = notificationObserver
        notificationObserver = next
        lock.unlock()
        if let previous { center.removeObserver(previous) }
    }

    private func notify(_ change: Change) {
        lock.lock()
        let handlers = Array(observers.values)
        lock.unlock()
        for handler in handlers { handler(change) }
    }
}

/// Log lines only. Not `Trace.line`: the installed tracer already writes stderr.
public enum PlaybackDiag {
    public static func id(_ engine: AVAudioEngine?) -> String {
        guard let engine else { return "nil" }
        return String(format: "%06x", UInt(bitPattern: ObjectIdentifier(engine).hashValue) & 0xFF_FFFF)
    }

    public static func nowMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    public static func log(_ message: String) {
        let line = "[canvas diag] t=\(nowMs())ms \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
        Trace.forward(line, channel: .voice)
    }

    private struct Unchecked: @unchecked Sendable { let body: () -> Void }

    public static func later(ms: Int, _ body: @escaping () -> Void) {
        let box = Unchecked(body: body)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(ms)) { box.body() }
    }
}
