#if DEBUG
import Base
import Foundation
import Perceive

/// Unlike `SimTranscriber`, `reset()` keeps the armed line: a barge-in resets the ASR before the turn's end arrives.
actor ScriptedTranscriber: StreamingTranscribing {
    private var pending = ""

    func arm(_ text: String) { pending = text }
    func append(_ audio: CapturedAudio) async throws {}
    func volatileTranscript() async -> String { pending }
    func confirmTranscript() async throws -> String {
        let text = pending
        pending = ""
        return text
    }
    func reset() async {}
}

struct ScenarioSilentCapture: ContinuousAudioCapturing {
    func startContinuousCapture(
        onChunk: @escaping @Sendable (CapturedAudio) -> Void,
        onFatalError: @escaping @Sendable (String) -> Void
    ) throws {}
    func stopContinuousCapture() {}
}

/// Both taps observe; neither consumes.
actor ScenarioTapPair: FrameProcessor {
    private let first: any FrameProcessor
    private let second: any FrameProcessor
    init(first: any FrameProcessor, second: any FrameProcessor) {
        self.first = first
        self.second = second
    }
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        _ = await first.process(frame, push: push)
        _ = await second.process(frame, push: push)
        return .pass
    }
    func interrupted(push: Push) async {
        await first.interrupted(push: push)
        await second.interrupted(push: push)
    }
    func interrupted(reason: InterruptionReason, push: Push) async {
        await first.interrupted(reason: reason, push: push)
        await second.interrupted(reason: reason, push: push)
    }
}

/// Text mode drives turn frames through the shipped `InterruptionController`; audio mode speaks into BlackHole 2ch as the default input.
@MainActor
final class ScriptedVoice {
    nonisolated static let blackHole = "BlackHole 2ch"

    let input: ScenarioCase.Input
    let transcriber = ScriptedTranscriber()
    private let signals: ScenarioPipelineSignals

    init(input: ScenarioCase.Input, signals: ScenarioPipelineSignals) {
        self.input = input
        self.signals = signals
    }

    func install() {
        switch input {
        case .text:
            ScenarioHooks.transcriber = transcriber
            ScenarioHooks.microphone = ScenarioSilentCapture()
        case .audio:
            break
        }
    }

    func prepareMicrophone() -> String? {
        guard input == .audio else { return nil }
        // CANVAS_SCENARIO_INPUT names another input for a capture probe.
        let device = ProcessInfo.processInfo.environment["CANVAS_SCENARIO_INPUT"] ?? Self.blackHole
        return ScenarioAudioDevices.useAsDefaultDevices(named: device)
    }

    func say(_ line: String, voice: VoiceModel) async -> String? {
        switch input {
        case .text:
            await transcriber.arm(line)
            Trace.line("scenario: say (text) \"\(line)\"")
            let before = signals.now
            guard await voice.scenarioPush(UserStartedSpeakingFrame()) else {
                return "no conversation is running"
            }
            _ = await voice.scenarioPush(VoiceActivityFrame(probability: 1, isAboveThreshold: true))
            _ = await voice.scenarioPush(InterimTranscriptionFrame(text: line))
            // Wait for the controller's decision on the partial: a turn end pushed before it is flushed by the interruption.
            _ = await until(seconds: 3) {
                $0.headInterruptions > before.headInterruptions
                    || $0.partialsPastController > before.partialsPastController
            }
            let decided = signals.now
            if decided.headInterruptions > before.headInterruptions {
                // The VAD keeps speech after a barge-in as the next turn's start, so end the line once the chain has reset.
                let settled = await until(seconds: 5) { $0.tailInterruptions > before.tailInterruptions }
                try? await Task.sleep(for: .milliseconds(150))
                Trace.line("scenario: say (text): the line raised a barge-in; ending it "
                           + (settled ? "after the interruption reached the last node"
                                      : "after 5 s (the interruption was not seen at the last node)"))
                await transcriber.arm(line)
            }
            _ = await voice.scenarioPush(UserStoppedSpeakingFrame(
                reason: .silence, decisionReason: "scenario", silenceSeconds: 0))
            return nil
        case .audio:
            Trace.line("scenario: say (audio) \"\(line)\" into \(Self.blackHole)")
            return await Self.speak(line)
        }
    }

    private func until(seconds: TimeInterval,
                       _ condition: (ScenarioPipelineSignals.Counts) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition(signals.now) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition(signals.now)
    }

    nonisolated private static func speak(_ line: String) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-a", blackHole, line]
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus == 0
                                    ? nil : "say exited with status \(finished.terminationStatus)")
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: "say did not start: \(error.localizedDescription)")
            }
        }
    }
}
#endif
