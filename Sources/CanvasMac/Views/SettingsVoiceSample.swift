import AVFoundation
import IsolationKit
import SwiftUI

/// A recorded sample wins over one learned automatically.
struct VoiceSampleSetting: View {
    let voice: VoiceModel

    private enum Phase: Equatable {
        case idle
        case recording
        case review
        case failed(String)
    }

    @State private var info = VoiceSampleStore.shared.info()
    @State private var phase: Phase = .idle
    @State private var draft: [Float] = []
    @State private var level: Float = 0
    @State private var player: AVAudioPlayer?

    static let recordSeconds: Double = 5

    var body: some View {
        SettingItem(label: "Your voice", anchor: "voiceSample") {
            Text(statusLine)
                .font(Typography.body)
            switch phase {
            case .idle, .failed:
                HStack(spacing: Space.sm) {
                    Button(info == nil ? "Learn my voice" : "Learn my voice again") { record() }
                    if info != nil {
                        Button("Forget my voice") {
                            VoiceSampleStore.shared.forget()
                            info = nil
                        }
                    }
                }
                if case let .failed(message) = phase {
                    Consequence(message, warns: true)
                }
            case .recording:
                HStack(spacing: Space.sm) {
                    ProgressView(value: Double(min(1, level * 8)))
                        .frame(maxWidth: 200)
                    Text("Recording. Read a sentence aloud in your normal voice.")
                        .font(Typography.body)
                        .foregroundStyle(.secondary)
                }
            case .review:
                HStack(spacing: Space.sm) {
                    Button("Play") { play() }
                    Button("Save") { save() }
                    Button("Redo") { record() }
                }
            }
            Consequence("Bicycle uses a few seconds of your voice to tell it apart from other voices. "
                        + "Without a recording, it learns your voice from the first few seconds you speak "
                        + "while it is not talking. The sample stays on this Mac. Takes effect on your next "
                        + "conversation.")
        }
    }

    private var statusLine: String {
        guard let info else { return "Not learned yet" }
        switch info.source {
        case .recorded:
            return "Recorded by you"
        case .automatic:
            return "Learned automatically on "
                + info.date.formatted(date: .abbreviated, time: .omitted)
        }
    }

    private func record() {
        player?.stop()
        phase = .recording
        level = 0
        let voice = voice
        Task { @MainActor in
            do {
                let samples = try await voice.recordVoiceSample(seconds: Self.recordSeconds) { rms in
                    Task { @MainActor in level = rms }
                }
                draft = samples
                phase = .review
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func play() {
        player?.stop()
        player = try? AVAudioPlayer(data: PCMWAV.encode(draft, sampleRate: 16_000))
        player?.play()
    }

    private func save() {
        player?.stop()
        let input = AVCaptureDevice.default(for: .audio)
        let saved = VoiceSampleStore.Info(
            source: .recorded, date: Date(), inputDeviceUID: input?.uniqueID,
            inputDeviceName: input?.localizedName, seconds: Double(draft.count) / 16_000)
        do {
            try VoiceSampleStore.shared.save(draft, info: saved)
            FileHandle.standardError.write(Data(String(
                format: "[canvas voice] voice sample: saved %.1f s recorded by the person (%@)\n",
                saved.seconds, saved.inputDeviceName ?? "unknown device").utf8))
            info = saved
            draft = []
            phase = .idle
        } catch {
            phase = .failed("Could not save the recording: \(error.localizedDescription)")
        }
    }
}
