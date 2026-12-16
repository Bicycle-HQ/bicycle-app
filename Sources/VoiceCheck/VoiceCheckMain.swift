// Not `main.swift`: that name makes top-level code, which conflicts with `@main`.

import AVFoundation
import KnowledgeBase
import FluidAudio
import Foundation
import Base
import Runtime

/// Measures the voice path, which unit tests cannot reach because `CanvasMac` is an executable target.
@main
struct VoiceCheck {
    static func main() async {
        // First: `Trace` drops lines until a tracer is installed.
        Trace.install(StderrTracer())
        let args = CommandLine.arguments

        if args.count > 1, args[1] == "voxlock" {
            do {
                try VoxLockBench.run(Array(args.dropFirst(2)))
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "live" {
            do {
                try await runLive(arguments: Array(args.dropFirst(2)))
            } catch let error as LiveError {
                if case .helpRequested = error {
                    print(LiveConfig.usage)
                    exit(0)
                }
                print("FAIL — \(error)")
                print("\n\(LiveConfig.usage)")
                exit(1)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "replaycheck" {
            do {
                let fixture = argValue("--fixture", in: args) ?? "Tests/Fixtures/tc1/03-short-fluent.wav"
                try await runReplayCheck(fixture: fixture)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "bargein" {
            do {
                try await runBargeIn(arguments: Array(args.dropFirst(2)))
            } catch let error as LiveError {
                if case .helpRequested = error {
                    print(BargeInConfig.usage)
                    exit(0)
                }
                print("FAIL — \(error)")
                print("\n\(BargeInConfig.usage)")
                exit(1)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "aecproof" {
            do {
                try await AecProof.run(arguments: Array(args.dropFirst(2)))
            } catch let error as LiveError {
                if case .helpRequested = error {
                    print(AecProof.usage)
                    exit(0)
                }
                print("FAIL — \(error)")
                print("\n\(AecProof.usage)")
                exit(1)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 2, args[1] == "voicesamples" {
            do {
                try await PocketVoiceSamples.run(directory: args[2])
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "ttsbench" {
            do {
                // One PocketTTS arm per process: each loads ~939 MB of CoreML models, and two measure swap pressure.
                try await runTTSBench(arm: args.count > 2 ? args[2] : "all")
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "converse" {
            do {
                try await runConverse(arguments: Array(args.dropFirst(2)))
            } catch let error as LiveError {
                if case .helpRequested = error {
                    print(ConverseConfig.usage)
                    exit(0)
                }
                print("FAIL — \(error)")
                print("\n\(ConverseConfig.usage)")
                exit(1)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "eou" {
            let fixturesPath = argValue("--fixtures", in: args) ?? "Tests/Fixtures/tc1"
            let sweepArg = argValue("--sweep", in: args) ?? "600,900,1280,1600,2000"
            let tier = Int(argValue("--tier", in: args) ?? "1") ?? 1
            let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
            let sweep = sweepArg.split(separator: ",").compactMap { Int($0) }
            do {
                try await runEou(tier: tier, fixtures: fixtures, sweep: sweep)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "onset" {
            let fixturesPath = argValue("--fixtures", in: args) ?? "Tests/Fixtures/tc1"
            let clipsArg = argValue("--clips", in: args)
            let clipIDs = clipsArg?.split(separator: ",").map(String.init) ?? []
            let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
            do {
                try await runOnsetProbe(fixtures: fixtures, clipIDs: clipIDs)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "bargein" {
            let fixturesPath = argValue("--fixtures", in: args) ?? "Tests/Fixtures/tc1"
            let clipsArg = argValue("--clips", in: args)
            let clipIDs = clipsArg?.split(separator: ",").map(String.init) ?? []
            let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
            do {
                try await runBargeInProbe(fixtures: fixtures, clipIDs: clipIDs)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "asrspike" {
            let fixturesPath = argValue("--fixtures", in: args) ?? "Tests/Fixtures/tc1"
            let clipsArg = argValue("--clips", in: args)
            let clipIDs = clipsArg?.split(separator: ",").map(String.init) ?? []
            let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
            do {
                try await runASRSpike(fixtures: fixtures, clipIDs: clipIDs)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "parakeetsweep" {
            let fixturesPath = argValue("--fixtures", in: args) ?? "Tests/Fixtures/tc1"
            let clipsArg = argValue("--clips", in: args)
            let clipIDs = clipsArg?.split(separator: ",").map(String.init) ?? []
            let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
            do {
                try await runParakeetConfigSweep(fixtures: fixtures, clipIDs: clipIDs)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "parakeetwindow" {
            let configLabels = (argValue("--configs", in: args))?
                .split(separator: ",").map(String.init) ?? []
            let setNames = (argValue("--sets", in: args))?
                .split(separator: ",").map(String.init) ?? ["tc1", "midpause"]
            do {
                let sets = try setNames.map { name in
                    try loadSweepSet(
                        name: name,
                        directory: URL(fileURLWithPath: "Tests/Fixtures/\(name)", isDirectory: true))
                }
                let clipsArg = argValue("--clips", in: args)
                let clipIDs = clipsArg?.split(separator: ",").map(String.init) ?? []
                try await runParakeetWindowSweep(
                    sets: sets, configLabels: configLabels, clipIDs: clipIDs)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if args.count > 1, args[1] == "eoupad" {
            let fixturesPath = argValue("--fixtures", in: args) ?? "Tests/Fixtures/tc1"
            let clipsArg = argValue("--clips", in: args)
            let clipIDs = clipsArg?.split(separator: ",").map(String.init) ?? []
            let fixtures = URL(fileURLWithPath: fixturesPath, isDirectory: true)
            do {
                try await runEouPaddingExperiment(fixtures: fixtures, clipIDs: clipIDs)
            } catch {
                print("FAIL — \(error)")
                exit(1)
            }
            exit(0)
        }

        if let i = args.firstIndex(of: "--context"), i + 1 < args.count {
            let sessionID = args[i + 1]
            do {
                let assembled = try VoiceContext(store: FactStore()).assemble(sessionID: sessionID)
                print("session: \(sessionID)")
                print("hasFacts: \(assembled.hasFacts)")
                print("prompt chars: \(assembled.prompt.count), cacheable prefix: \(assembled.cacheablePrefixLength)")
                print("---- context the model would receive ----")
                print(assembled.prompt.prefix(1600))
            } catch {
                print("FAILED: \(error)")
                exit(1)
            }
            exit(0)
        }

        if let i = args.firstIndex(of: "--ask"), i + 2 < args.count {
            await runFullTurn(sessionID: args[i + 1], question: args[i + 2])
            exit(0)
        }

        if let i = args.firstIndex(of: "--speak"), i + 1 < args.count {
            await measureSpeech(args[i + 1])
            exit(0)
        }

        print("VoiceCheck — VOI-19 TC5/TC6\n")

        probeMicrophone()


        let rss0 = residentMegabytes()
        print(String(format: "memory before load: %.0f MB", rss0))

        let loadStart = Date()
        let manager = AsrManager(config: .default)
        do {
            let models = try await AsrModels.downloadAndLoad()
            try await manager.loadModels(models)
        } catch {
            print("FAIL — models did not load: \(error)")
            exit(1)
        }
        let loadSeconds = Date().timeIntervalSince(loadStart)
        let rss1 = residentMegabytes()
        // M1/8GB: first run downloads ~1 GB, second compiles for ANE, then ~0.4 s.
        print(String(format: "TC5 model load: %.2fs", loadSeconds))
        print(String(format: "TC6 memory after load: %.0f MB  (delta %.0f MB)", rss1, rss1 - rss0))

        let phrase = "The coordinator was renamed and the tests still pass."
        guard let samples = synthesise(phrase) else {
            print("FAIL — could not synthesise test audio")
            exit(1)
        }
        print(String(format: "\nsynthesised %.2fs of speech at 16 kHz", Double(samples.count) / 16_000))

        let asrStart = Date()
        do {
            var decoderState = try TdtDecoderState()
            let result = try await manager.transcribe(samples, decoderState: &decoderState)
            print(String(format: "transcription: %.2fs", Date().timeIntervalSince(asrStart)))
            print("spoken:      \"\(phrase)\"")
            print("transcribed: \"\(result.text)\"")

            let ok = result.text.range(of: "renamed", options: .caseInsensitive) != nil
            print(ok ? "\nPASS — the model heard the phrase." : "\nFAIL — transcript does not match.")
            exit(ok ? 0 : 1)
        } catch {
            print("FAIL — transcription threw: \(error)")
            exit(1)
        }
    }

    static func runFullTurn(sessionID: String, question: String) async {
        print("asking: \"\(question)\"\n")

        guard let samples = synthesise(question) else {
            print("FAIL — could not synthesise the question"); exit(1)
        }
        let manager = AsrManager(config: .default)
        do {
            let models = try await AsrModels.downloadAndLoad()
            try await manager.loadModels(models)
        } catch { print("FAIL — models: \(error)"); exit(1) }

        let heard: String
        do {
            var decoderState = try TdtDecoderState()
            heard = try await manager.transcribe(samples, decoderState: &decoderState).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch { print("FAIL — transcription: \(error)"); exit(1) }
        print("heard:  \"\(heard)\"")

        guard let credential = VoiceCredential.resolve(repoPath: FileManager.default.currentDirectoryPath) else {
            print("FAIL — no credential; add CLAUDE_CODE_OAUTH_TOKEN to .env"); exit(1)
        }

        let context: VoiceContext.Assembled
        do { context = try VoiceContext(store: FactStore()).assemble(sessionID: sessionID) }
        catch { print("FAIL — context: \(error)"); exit(1) }
        print("context: \(context.prompt.count) chars, hasFacts=\(context.hasFacts)\n")

        do {
            let request = try VoiceRequest.build(credential: credential, context: context, utterance: heard)
            let started = Date()
            let (data, response) = try await BicycleAuthorization.data(for: request.urlRequest)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                print("FAIL — HTTP \(http.statusCode): \(String(decoding: data.prefix(400), as: UTF8.self))")
                exit(1)
            }
            let reply = try VoiceReply.parse(data, wireFormat: credential.wireFormat)
            print(String(format: "answered in %.2fs:\n", Date().timeIntervalSince(started)))
            print(reply.text)
            if let dispatch = reply.dispatch { print("\n[would dispatch] \(dispatch.brief)") }
        } catch { print("FAIL — model call: \(error)"); exit(1) }
    }

    static func measureSpeech(_ text: String) async {
        let words = text.split(separator: " ").count
        print("words: \(words)\n")
        print(" rate   first audio   whole utterance   words/min")
        for rate in [AVSpeechUtteranceDefaultSpeechRate, Float(0.52), Float(0.55), Float(0.58)] {
            let probe = SpeechProbe()
            probe.rate = rate
            let started = Date()
            let latency = await probe.timeToFirstAudio(text)
            let total = Date().timeIntervalSince(started)
            print(String(format: " %.2f   %8.0f ms   %11.1f s   %9.0f",
                         rate, latency * 1000, total, Double(words) / total * 60))
        }
        print("\n(natural conversational pace is roughly 150 words/min)")
    }

    static func probeMicrophone() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        let name: String
        switch status {
        case .authorized: name = "authorized"
        case .denied: name = "DENIED"
        case .restricted: name = "restricted"
        case .notDetermined: name = "not yet asked"
        @unknown default: name = "unknown"
        }
        print("microphone permission: \(name)")

        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        print(String(format: "input format: %.0f Hz, %u ch", format.sampleRate, format.channelCount))

        guard format.sampleRate > 0, format.channelCount > 0 else {
            print("=> input node reports NO usable format; startCapture() would throw noInputDevice\n")
            return
        }
        do {
            engine.prepare()
            try engine.start()
            engine.stop()
            print("=> AVAudioEngine started and stopped cleanly\n")
        } catch {
            let ns = error as NSError
            print("=> AVAudioEngine.start() THREW")
            print("   localizedDescription: \"\(error.localizedDescription)\"")
            print("   domain: \(ns.domain)  code: \(ns.code)\n")
        }
    }

    /// 16 kHz mono float, the shape `CapturedAudio` carries.
    static func synthesise(_ text: String) -> [Float]? {
        // WAVE, not AIFF: `say` rejects float data in an AIFF container.
        let wave = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("voicecheck-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wave) }

        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", wave.path, "--data-format=LEF32@16000", "--file-format=WAVE", text]
        do {
            try say.run()
            say.waitUntilExit()
            guard say.terminationStatus == 0 else { return nil }
        } catch { return nil }

        guard let file = try? AVAudioFile(forReading: wave) else { return nil }
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)
        ) else { return nil }
        do { try file.read(into: buffer) } catch { return nil }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    static func argValue(_ flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// Via `ps`: `mach_task_self_` is a global `var` Swift 6 will not let a concurrent context read.
    static func residentMegabytes() -> Double {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-o", "rss=", "-p", String(ProcessInfo.processInfo.processIdentifier)]
        let pipe = Pipe()
        ps.standardOutput = pipe
        do {
            try ps.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            ps.waitUntilExit()
            let kilobytes = Double(String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            return kilobytes / 1024
        } catch {
            return 0
        }
    }
}

/// Uses the didStart callback, not the time of the queueing call.
final class SpeechProbe: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private var startedAt: Date?
    private var onFirstAudio: ((TimeInterval) -> Void)?
    private var onDone: (() -> Void)?

    var rate: Float = AVSpeechUtteranceDefaultSpeechRate

    func timeToFirstAudio(_ text: String) async -> TimeInterval {
        synthesizer.delegate = self
        var latency: TimeInterval = 0
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            onFirstAudio = { latency = $0 }
            onDone = { continuation.resume() }
            startedAt = Date()
            let utterance = AVSpeechUtterance(string: text)
            utterance.rate = rate
            synthesizer.speak(utterance)
        }
        return latency
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        if let startedAt { onFirstAudio?(Date().timeIntervalSince(startedAt)) }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onDone?(); onDone = nil
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onDone?(); onDone = nil
    }
}
