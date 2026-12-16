import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Perceive
import PerceiveCore
import Decide
import Compose
import Stage
import Work

#if DEBUG
/// Output is the golden `Tests/Fixtures/mac-chain-topology.txt`. Builds only: nothing starts, opens or sends.
enum TopologyCheck {
    struct Config {
        let name: String
        let textOnly: Bool
        let boardSide: Bool
    }

    static let configs = [
        Config(name: "typed-bare", textOnly: true, boardSide: false),
        Config(name: "typed-app", textOnly: true, boardSide: true),
        Config(name: "voice-bare", textOnly: false, boardSide: false),
        Config(name: "voice-app", textOnly: false, boardSide: true),
    ]

    @MainActor
    static func run(arguments: [String]) async -> Int32 {
        var output = ""
        for config in configs {
            do {
                output += try await dump(config)
            } catch {
                print("topology: \(config.name) did not build — \(error.localizedDescription)")
                return 1
            }
        }
        if let index = arguments.firstIndex(of: "--out"), index + 1 < arguments.count {
            do {
                try output.write(toFile: arguments[index + 1], atomically: true, encoding: .utf8)
            } catch {
                print("topology: could not write — \(error.localizedDescription)")
                return 1
            }
        } else {
            print(output, terminator: "")
        }
        return 0
    }

    @MainActor
    static func dump(_ config: Config) async throws -> String {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("bicycle-topology").path
        try? FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        let boardID = UUID()
        let scope = ConversationScope.board(id: boardID, sessionID: "topology")
        let registry = CanvasCoordinatorRegistry()
        let names = NameBox()
        let provider: BoardContextProvider? = config.boardSide ? BoardContextProvider(registry: registry) : nil
        let noSelection: @Sendable () -> AnchoredTurnProcessor.Selection? = { nil }
        let selection: (@Sendable () -> AnchoredTurnProcessor.Selection?)? = config.boardSide ? noSelection : nil
        let observes = config.boardSide && !config.textOnly
        let ignoreResponse: @Sendable (VoicePipelineFactory.AssistantResponseEvent) async -> Void = { _ in }
        let ignoreSpeech: @Sendable (String) async -> Void = { _ in }
        let onResponse = observes ? ignoreResponse : nil
        let onSpeech = observes ? ignoreSpeech : nil
        let vad: (any VoiceActivityClassifying)? = config.textOnly ? nil : SimNeverSpeechVAD()
        let transcriber: (any StreamingTranscribing)? = config.textOnly ? nil : SimTranscriber()
        let tap: @Sendable (String) -> (any FrameProcessor)? = { name in
            names.append(name)
            return nil
        }
        let built = try await VoicePipelineFactory.build(
            sessionID: "topology",
            repoPath: repo,
            voiceTuning: VoiceTuningSettings(firstChunkCharacters: 40),
            microphone: SilentCapture(),
            sender: URLSessionSender(),
            speechPlayer: SimSilentPlayer(),
            dispatcher: TopologyDispatcher(),
            vad: vad,
            transcriber: transcriber,
            conversationScope: scope,
            boardContextProvider: provider,
            selection: selection,
            tap: tap,
            onAssistantResponse: onResponse,
            onSpeechStarted: onSpeech,
            textOnly: config.textOnly)
        let types = built.pipeline.processorTypeNames
        let stages = names.values
        var lines = ["[\(config.name)]"]
        for (index, name) in stages.enumerated() {
            lines.append("\(name) \(index < types.count ? types[index] : "?")")
        }
        if types.count != stages.count { lines.append("! \(types.count) processors for \(stages.count) stages") }
        return lines.joined(separator: "\n") + "\n"
    }

    final class NameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        func append(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
        var values: [String] { lock.lock(); defer { lock.unlock() }; return names }
    }

    struct TopologyDispatcher: VoiceDispatching {
        func dispatch(_ confirmed: ConfirmedBrief) async throws {}
    }
}
#endif
