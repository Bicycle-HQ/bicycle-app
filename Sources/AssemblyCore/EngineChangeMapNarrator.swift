import Foundation
import Base
import RuntimeCore
import Compose

// The change map walk's notes on the web: the same voice-lane call as the Mac's
// `LiveChangeMapNarrator`, traced `purpose=change_map_notes`.

extension BicycleEngine {
    nonisolated static func changeMapNarrator(models: any ModelCalling,
                                              route: @escaping @Sendable () -> (credential: VoiceCredential, model: String))
        -> ChangeMapNarrator {
        ChangeMapNarrator(trace: { Trace.line($0) }) { instructions, message in
            let (credential, model) = route()
            let request = try VoiceRequest.buildClassifierRequest(
                credential: credential, model: model, instructions: instructions, message: message,
                maxTokens: ChangeMapNarrator.maxOutputTokens, temperature: 0, purpose: "change_map_notes")
            let result = await ModelTrace.$purpose.withValue("change_map_notes") {
                await models.call(ModelCall(request: request, wireFormat: credential.wireFormat, authorize: nil))
            }
            switch result {
            case let .success(reply): return reply.text
            case let .failure(failure): throw failure
            }
        }
    }
}
