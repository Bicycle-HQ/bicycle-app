import AVFoundation
import Foundation
import Observation

/// Samples are bundled recordings, never synthesised; a voice with no recording shows no play button.
@MainActor
@Observable
final class VoiceSampleAudition: NSObject, AVAudioPlayerDelegate {

    enum State: Equatable {
        case idle
        case speaking(String)
        case failed(String)
    }

    private(set) var state: State = .idle

    /// The two voice lists share ids, so they cannot share a folder.
    @ObservationIgnored private let folder: String
    @ObservationIgnored private var player: AVAudioPlayer?

    init(folder: String) {
        self.folder = folder
    }

    func sample(for voice: String) -> URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        var url = resources.appendingPathComponent("VoiceSamples", isDirectory: true)
        if !folder.isEmpty { url.appendPathComponent(folder, isDirectory: true) }
        url.appendPathComponent("\(voice).mp3")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Interrupts rather than queues: pressing a second row is how voices are compared.
    func play(voice: String) {
        stop()
        guard let url = sample(for: voice) else {
            state = .failed("There is no sample of this voice.")
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            self.player = player
            player.play()
            state = .speaking(voice)
        } catch {
            state = .failed("That sample could not be played: \(error.localizedDescription)")
        }
    }

    func stop() {
        player?.stop()
        player = nil
        state = .idle
    }

    nonisolated func audioPlayerDidFinishPlaying(_ finished: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(finished)
        Task { @MainActor in
            guard let player = self.player, ObjectIdentifier(player) == id else { return }
            self.player = nil
            self.state = .idle
        }
    }
}
