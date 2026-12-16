import Foundation
import EchoKit
import IsolationKit

/// Times VoxLock as the app runs it: 4096-sample (256 ms) paced pushes. `.f32` files are raw float32 at 16 kHz.
enum VoxLockBench {
    static let usage = """
    usage: VoiceCheck voxlock --sample <wav|f32> --input <wav|f32> [--threads N] [--localvqe] [--unpaced] [--out <wav|f32>]
           VoiceCheck voxlock --isolator --store <dir> [--sample <wav|f32>] --input <wav|f32> [--threads N] [--out <wav|f32>]
             runs the app's VoxLockIsolator; without --sample the store starts empty and it learns one
    """

    static func run(_ arguments: [String]) throws {
        var sample: String?
        var input: String?
        var out: String?
        var threads = 1
        var localvqe = false
        var paced = true
        var isolator = false
        var storeDir: String?
        var it = arguments.makeIterator()
        while let a = it.next() {
            switch a {
            case "--sample": sample = it.next()
            case "--input": input = it.next()
            case "--out": out = it.next()
            case "--threads": threads = Int(it.next() ?? "") ?? 1
            case "--localvqe": localvqe = true
            case "--unpaced": paced = false
            case "--isolator": isolator = true
            case "--store": storeDir = it.next()
            default: print(usage); exit(2)
            }
        }
        if isolator {
            guard let input, let mix = read(input), let storeDir else { print(usage); exit(2) }
            try runIsolator(mix: mix, sample: sample.flatMap(read), storeDir: storeDir, threads: threads, out: out)
            return
        }
        guard let sample, let input, let voice = read(sample), let mix = read(input) else {
            print(usage); exit(2)
        }

        let models = try VoxLockModels(threads: threads)
        print(String(format: "models loaded in %.0f ms (threads=%d, %@)", models.loadMilliseconds,
                     threads, VoxLockModels.precision))
        guard let fitted = VoiceSampleSelection.fit(voice) else {
            print("voice sample shorter than 3 s"); exit(1)
        }
        var enrolMs: [Double] = []
        var enrolled: VoxLockVoice?
        for _ in 0..<3 {
            let t = DispatchTime.now().uptimeNanoseconds
            enrolled = try models.enroll(fitted)
            enrolMs.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        print("enrol ms (3 runs): " + enrolMs.map { String(format: "%.1f", $0) }.joined(separator: " "))

        let canceller = localvqe ? try LocalVQEEchoCanceller(model: .echoOnly) : nil
        if let canceller { canceller.setNoiseGate(enabled: true, thresholdDBFS: LocalVQEEchoCanceller.noiseGateThresholdDBFS) }
        let stream = try VoxLockStream(models: models, voice: enrolled!)
        let chunk = 4096
        var output: [Float] = []
        var voxMs: [Double] = []
        var vqeMs: [Double] = []
        var frames = 0, runs = 0
        let start = DispatchTime.now().uptimeNanoseconds
        var index = 0
        for at in stride(from: 0, to: mix.count - chunk + 1, by: chunk) {
            if paced {
                let due = start + UInt64(index) * 256_000_000
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { usleep(useconds_t((due - now) / 1000)) }
            }
            index += 1
            var piece = Array(mix[at..<(at + chunk)])
            if let canceller {
                let t = DispatchTime.now().uptimeNanoseconds
                piece = canceller.process(near: piece, far: [Float](repeating: 0, count: chunk))
                vqeMs.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            }
            let t = DispatchTime.now().uptimeNanoseconds
            output += try stream.push(piece)
            voxMs.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            let counts = stream.takeRunCounts()
            frames += counts.frames
            runs += counts.runs
        }
        output += try stream.flush()

        func stats(_ v: [Double]) -> String {
            guard !v.isEmpty else { return "none" }
            let sorted = v.sorted()
            let mean = v.reduce(0, +) / Double(v.count)
            let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
            return String(format: "mean %.1f p95 %.1f max %.1f ms (first %.1f)", mean, p95, sorted.last!, v[0])
        }
        let steady = Array(voxMs.dropFirst())
        let steadyMean = steady.isEmpty ? 0 : steady.reduce(0, +) / Double(steady.count)
        print("voxlock per 256 ms push: \(stats(voxMs)); RTF \(String(format: "%.2f", steadyMean / 256)) "
              + "(\(runs) runs, \(frames) frames, \(runs == 0 ? 0 : frames / runs) frames per run)")
        if canceller != nil {
            let vqeMean = vqeMs.reduce(0, +) / Double(max(1, vqeMs.count))
            print("localvqe v1.4 per push: \(stats(vqeMs)); combined RTF "
                  + String(format: "%.2f", (steadyMean + vqeMean) / 256))
        }
        print("samples in \(mix.count / chunk * chunk), out \(output.count)")
        if let out { write(output, to: out) }
    }

    static func runIsolator(mix: [Float], sample: [Float]?, storeDir: String, threads: Int, out: String?) throws {
        let store = VoiceSampleStore(folder: URL(fileURLWithPath: storeDir))
        store.forget()
        if let sample {
            try store.save(sample, info: .init(source: .recorded, date: Date(), inputDeviceUID: "bench",
                                               inputDeviceName: "bench", seconds: Double(sample.count) / 16_000))
        }
        let isolator = VoxLockIsolator(
            threads: threads, store: store, device: .init(uid: "bench", name: "bench"),
            log: { print($0) }, onFailure: { print("FAILED: \($0)") })
        let chunk = 4096
        var output: [Float] = []
        let start = DispatchTime.now().uptimeNanoseconds
        var index = 0
        var lastState = ""
        for at in stride(from: 0, to: mix.count - chunk + 1, by: chunk) {
            let due = start + UInt64(index) * 256_000_000
            let now = DispatchTime.now().uptimeNanoseconds
            if due > now { usleep(useconds_t((due - now) / 1000)) }
            index += 1
            let piece = Array(mix[at..<(at + chunk)])
            let y = isolator.process(piece, replyPlaying: false)
            precondition(y.count == piece.count)
            output += y
            let state = isolator.currentState.rawValue
            if state != lastState { print(String(format: "t=%.2fs state=%@", Double(at) / 16_000, state)); lastState = state }
        }
        let stats = isolator.takeStats()
        print(String(format: "isolated chunks %d of %d, mean %.1f p95 %.1f max %.1f ms, RTF %.2f, "
                     + "%d frames in %d runs, removed %.1f dB, learned frames %d",
                     stats.isolatedChunks, stats.chunks, stats.meanMs, stats.p95Ms, stats.maxMs,
                     stats.realTimeFactor, stats.frames, stats.runs, stats.removedDB, stats.learnedFrames))
        if let info = store.info() { print("store: source=\(info.source.rawValue) seconds=\(info.seconds)") }
        if let out { write(output, to: out) }
    }

    static func read(_ path: String) -> [Float]? {
        let url = URL(fileURLWithPath: path)
        if path.hasSuffix(".f32") {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        guard let wav = PCMWAV.read(url), wav.sampleRate == 16_000 else { return nil }
        return wav.samples
    }

    static func write(_ samples: [Float], to path: String) {
        let url = URL(fileURLWithPath: path)
        if path.hasSuffix(".f32") {
            samples.withUnsafeBufferPointer { try? Data(buffer: $0).write(to: url) }
        } else {
            try? PCMWAV.encode(samples, sampleRate: 16_000).write(to: url)
        }
        print("wrote \(path)")
    }
}
