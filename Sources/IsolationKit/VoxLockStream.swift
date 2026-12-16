import Foundation
import OnnxRuntimeBindings

/// Port of voxlock 1.3.0 `stream()`. Not thread-safe: one owner at a time.
public final class VoxLockStream {
    static let hop = 128
    static let window = 512
    static let pad = 256
    static let gain: Float = -0.5
    /// int8 output depends on how input is split into runs, so this matches the reference.
    public static let maxFramesPerRun = 100

    static let window2: [Float] = (0..<window).map { n in
        let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(n) / Double(window))
        return Float(w * w)
    }

    private let models: VoxLockModels
    private let voice: VoxLockVoice
    private var h: ORTValue
    private var c: ORTValue

    private var head: [Float] = []
    private var started = false
    /// Compacted only when `bufStart` passes half of it, so a run does not shift the whole buffer.
    private var buf: [Float] = []
    private var bufStart = 0
    private var ola = [Float](repeating: 0, count: window)
    private var env = [Float](repeating: 0, count: window)
    private var dropped = 0
    public private(set) var samplesIn = 0
    public private(set) var samplesOut = 0

    private var runs = 0
    private var framesRun = 0

    public init(models: VoxLockModels, voice: VoxLockVoice) throws {
        self.models = models
        self.voice = voice
        h = try VoxLockModels.zeroState()
        c = try VoxLockModels.zeroState()
    }

    public var heldSamples: Int { samplesIn - samplesOut }

    public func takeRunCounts() -> (runs: Int, frames: Int) {
        defer { runs = 0; framesRun = 0 }
        return (runs, framesRun)
    }

    public func push(_ x: [Float]) throws -> [Float] {
        samplesIn += x.count
        if !started {
            head += x
            guard head.count > Self.pad else { return [] }
            // torch.stft center=True, reflect padding.
            var padded = [Float]()
            padded.reserveCapacity(Self.pad + head.count + 4096)
            for i in 0..<Self.pad { padded.append(head[Self.pad - i]) }
            padded += head
            buf = padded
            bufStart = 0
            head = []
            started = true
            dropped = Self.pad
        } else {
            buf += x
        }
        let y = try runFrames()
        samplesOut += y.count
        return y
    }

    /// A stream that never started returns its input unchanged (sherpa's choice; the Python reference drops it).
    public func flush() throws -> [Float] {
        guard started else {
            let y = head
            head = []
            samplesOut += y.count
            return y
        }
        var x = Array(buf[bufStart...])
        let length = x.count
        if length >= Self.pad + 2 {
            for i in 0..<Self.pad { x.append(x[length - 2 - i]) }
        }
        let frames = 1 + max(0, x.count - Self.window) / Self.hop
        let whole = (frames - 1) * Self.hop + Self.window
        if x.count < whole { x += [Float](repeating: 0, count: whole - x.count) }
        buf = x
        bufStart = 0
        var y = try runFrames()
        for i in 0..<Self.window {
            y.append(ola[i] / (env[i] > 1e-11 ? env[i] : 1) * Self.gain)
        }
        let owed = max(0, samplesIn - samplesOut)
        if y.count > owed { y.removeLast(y.count - owed) }
        samplesOut += y.count
        buf = []
        bufStart = 0
        started = false
        return y
    }

    private func runFrames() throws -> [Float] {
        var out: [Float] = []
        while buf.count - bufStart >= Self.window {
            let available = buf.count - bufStart
            let frames = min(Self.maxFramesPerRun, 1 + (available - Self.window) / Self.hop)
            let span = (frames - 1) * Self.hop + Self.window
            let result = try buf.withUnsafeBufferPointer { all in
                try models.runChunk(
                    UnsafeBufferPointer(rebasing: all[bufStart..<(bufStart + span)]),
                    frames: frames, voice: voice, h: h, c: c)
            }
            h = result.h
            c = result.c
            runs += 1
            framesRun += frames

            let done = frames * Self.hop
            ola += [Float](repeating: 0, count: done)
            env += [Float](repeating: 0, count: done)
            result.frames.withUnsafeBufferPointer { fr in
                ola.withUnsafeMutableBufferPointer { o in
                    env.withUnsafeMutableBufferPointer { e in
                        for j in 0..<frames {
                            let at = j * Self.hop
                            let frame = j * Self.window
                            for i in 0..<Self.window {
                                o[at + i] += fr[frame + i]
                                e[at + i] += Self.window2[i]
                            }
                        }
                    }
                }
            }
            let cut = min(dropped, done)
            dropped -= cut
            out.reserveCapacity(out.count + done - cut)
            for i in cut..<done {
                out.append(ola[i] / (env[i] > 1e-11 ? env[i] : 1) * Self.gain)
            }
            ola.removeFirst(done)
            env.removeFirst(done)
            bufStart += done
            if bufStart > buf.count / 2 {
                buf.removeFirst(bufStart)
                bufStart = 0
            }
        }
        return out
    }
}
