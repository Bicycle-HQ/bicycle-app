import AVFoundation
import Base
import Foundation
import Observation

/// Plays only bundled clips: Bicycle Cloud speech needs a sign-in these screens come before. A missing or stale clip is not played.
@MainActor
@Observable
final class OnboardingVoice {
    struct Line: Equatable, Sendable {
        let id: String
        let text: String
    }

    private(set) var playingID: String?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var queued: [Line] = []
    @ObservationIgnored private var screen = ""

    func speak(_ lines: [Line], screen: String) {
        stop()
        self.screen = screen
        run(lines, screen: screen)
    }

    func append(_ line: Line, screen: String) {
        guard screen == self.screen else { return }
        if task == nil {
            run([line], screen: screen)
        } else {
            queued.append(line)
        }
    }

    var isSpeaking: Bool { task != nil }

    static func hasClip(_ line: Line) -> Bool {
        guard let url = folder?.appendingPathComponent("\(line.id).mp3"),
              FileManager.default.fileExists(atPath: url.path) else { return false }
        return recorded[line.id] == line.text
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        queued = []
        playingID = nil
        screen = ""
    }

    private func run(_ lines: [Line], screen: String) {
        task = Task { [weak self] in
            await self?.play(lines, screen: screen)
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.playingID = nil
            if !self.queued.isEmpty {
                let next = self.queued
                self.queued = []
                self.run(next, screen: screen)
            }
        }
    }

    private func play(_ lines: [Line], screen: String) async {
        for line in lines {
            guard !Task.isCancelled else { return }
            guard let url = Self.clip(for: line, screen: screen) else { continue }
            let player: AVAudioPlayer
            do {
                player = try AVAudioPlayer(contentsOf: url)
            } catch {
                Trace.line("onboarding voice screen=\(screen) failed id=\(line.id) reason=\(error.localizedDescription)")
                continue
            }
            self.player = player
            playingID = line.id
            player.play()
            while player.isPlaying, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !Task.isCancelled { Trace.line("onboarding voice screen=\(screen) ok id=\(line.id)") }
        }
    }

    // MARK: - The bundled clips

    private static var folder: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Onboarding/voice", isDirectory: true)
    }

    private static let recorded: [String: String] = {
        guard let url = folder?.appendingPathComponent("manifest.json"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return [:] }
        return manifest.lines
    }()

    private struct Manifest: Decodable {
        let lines: [String: String]
    }

    private static func clip(for line: Line, screen: String) -> URL? {
        guard let url = folder?.appendingPathComponent("\(line.id).mp3"),
              FileManager.default.fileExists(atPath: url.path) else {
            Trace.line("onboarding voice screen=\(screen) missing id=\(line.id)")
            return nil
        }
        guard recorded[line.id] == line.text else {
            Trace.line("onboarding voice screen=\(screen) missing id=\(line.id) reason=recorded from older copy")
            return nil
        }
        return url
    }
}

/// Keep each line on one source line: `scripts/render-onboarding-voice.sh` parses them.
extension OnboardingVoice.Line {
    static let agentsChecking = Self(id: "agents.checking", text: "We're looking for coding agents available in your terminal.")
    static let agentsFound = Self(id: "agents.found", text: "Found them. Let's move on.")
    static let agentsNone = Self(id: "agents.none", text: "I couldn't find any coding agents in your terminal. You may have them installed as apps, but the apps aren't reachable from the terminal. Do you want me to download one for you?")
    static let agentsManual = Self(id: "agents.manual", text: "Run the command for the agent you want in Terminal, then press Refresh.")
    static let agentsSignin = Self(id: "agents.signin", text: "Sign in to one of them, and I'll move on.")
    static let modeAsk = Self(id: "mode.ask", text: "Welcome to Bicycle. Which mode do you want to start in?")
    static let modeFast = Self(id: "mode.fast", text: "We pick the best models at the best price for the best experience. Inference runs in the cloud. It needs a sign-in.")
    static let modeLocal = Self(id: "mode.local", text: "Local runs everything on this Mac, so it stays private. It downloads the models first.")
    static let modeSettings = Self(id: "mode.settings", text: "You can change this any time in Settings.")
    static let modeChooseModels = Self(id: "mode.choose-models", text: "Choose the models Bicycle should use. Pick one for listening, one for voice and one for thinking.")
    static let modeNoModel = Self(id: "mode.no-model", text: "No local model is running. Add an OpenAI-compatible endpoint and its key.")
    static let modeEndpointOK = Self(id: "mode.endpoint-ok", text: "That endpoint works. Bicycle will think with it.")
    static let modeEndpointFailed = Self(id: "mode.endpoint-failed", text: "Bicycle could not use that endpoint. Check the address, the model and the key.")
    static let boardChoose = Self(id: "board.choose", text: "Last step. Take the five minute tour, or go straight to your first board.")
    static let boardReady = Self(id: "board.ready", text: "The downloads are done.")
    static let boardDownloadFailed = Self(id: "board.download-failed", text: "A download did not finish. Press Try again.")
    static let boardDownloading = Self(id: "board.downloading", text: "Listening and voice are still downloading. You can start when they finish.")
}
