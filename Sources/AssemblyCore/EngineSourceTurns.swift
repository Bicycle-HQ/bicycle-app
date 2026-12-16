import Foundation
import Base
import RuntimeCore
import Compose
import Stage

// "Show me the code in …" and answers from the held source on the web, through the shared
// `SourceTurnWriter`, at the settings' model's lowest effort. Both hooks are process-wide: a host
// that already installed them keeps its own.

extension BicycleEngine {
    func installSourceTurns() {
        guard !SourceTurnHook.shared.isSet else {
            Trace.line("engine: source turn hooks kept reason=another host installed them")
            return
        }
        let registry = surfaces.registry
        SourceTurnHook.shared.set { boardID, plan in
            await MainActor.run { SourceTurnWriter.staged(boardID: boardID, plan: plan, registry: registry) }
        }
        let settingsBox = settingsBox
        let model = CollaborationHTTPModel(client: capabilities.http, route: {
            let settings = settingsBox.current
            return CollaborationHTTPModel.Route(
                credential: settings.credential, model: settings.model,
                effort: CollaborationHTTPModel.lowestEffort(model: settings.model,
                                                            wire: settings.credential.wireFormat))
        })
        SourceAnswerWriterHook.shared.set { system, message in
            let name = "web/" + settingsBox.current.model
            let text = try await ModelTrace.$purpose.withValue(BicycleCloudModels.Purpose.sourceAnswer) {
                try await model.answer(system: system, messages: [ConversationMessage(role: .user, text: message)])
            }
            return (name, text)
        }
    }
}
