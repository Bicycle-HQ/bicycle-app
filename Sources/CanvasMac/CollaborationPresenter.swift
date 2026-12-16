import Base
import Runtime
import KnowledgeBase
import Whiteboard
import Compose
import VoiceTurn
import Stage
import Work
import Foundation
import JournalKit
import CanvasAssembly

extension CollaborationPresenter {
    /// The whiteboard side of the presentation seam; the collaboration model rides the authoring route, resolved per call.
    @MainActor
    static func make(registry: CanvasCoordinatorRegistry, manager: SessionManager, journal: Journal?,
                     boardContextProvider: BoardContextProvider, voice: VoiceModel,
                     whiteboardProcess: WhiteboardProcessIntent, adopter: WalkScriptAdopter,
                     scripts: WalkScriptStore) -> CollaborationPresenter {
        let experiments = ExampleExperimentController(registry: registry, adopter: adopter, scripts: scripts,
                                                        selectedBoard: { [weak manager] in manager?.selectedBoard?.id })
        let presenter = CollaborationPresenter(
            registry: registry,
            boardID: { [weak manager] in manager?.selectedBoard?.id },
            journalEvents: { id in (try? journal?.events(boardID: id)) ?? [] },
            model: CollaborationHTTPModel(client: URLSessionHTTPClient(), route: {
                let tuning = AppSettings.current
                guard let credential = AppRoutes.authoringCredential(tuning: tuning) else { return nil }
                return CollaborationHTTPModel.Route(
                    credential: credential,
                    model: AuthoringLanePlan.model(settings: tuning),
                    authorize: await AppRoutes.authoringAuthorize())
            }),
            // The board's central record, so the collaboration model sees what the voice saw.
            context: { id in boardContextProvider.record(for: id) },
            // Nothing drawn is said, not left silent.
            speak: { [weak voice] line in Task { @MainActor in await voice?.speakHeldLookupSummary(line) } },
            process: { [whiteboardProcess] request in
                whiteboardProcess.process(question: request.question, operation: request.operationID)
            },
            onScript: { boardID, script, startOver in
                await MainActor.run { experiments.install(script, boardID: boardID) }
                await adopter.adoptWalkScript(script, boardID: boardID, startOver: startOver)
            },
            owns: { [whiteboardProcess] boardID, operation in whiteboardProcess.owns(operation, boardID: boardID) },
            scripts: scripts,
            exampleWriter: exampleWriter(),
            makeDrawer: { registry, boardID, layout in
                CanvasDrawer(registry: registry, boardID: boardID, layout: layout ?? LayeredLayout(),
                             journalAuthor: CollaborationRunner.journalAuthor)
            })
        // Only the six-primitive form is shared; the mould form keeps its own calls.
        if ExampleFormMode.current == .primitives {
            ExampleWriterTasks.shared.setWriter { request in await presenter.writeExample(request) }
        }
        return presenter
    }

    /// The authoring route at its lowest effort on the Responses and Anthropic wires, resolved per call.
    static func lowEffortAuthoring() async -> CollaborationHTTPModel.Route? {
        let tuning = AppSettings.current
        guard let credential = AppRoutes.authoringCredential(tuning: tuning) else { return nil }
        let model = AuthoringLanePlan.model(settings: tuning)
        return CollaborationHTTPModel.Route(
            credential: credential, model: model, authorize: await AppRoutes.authoringAuthorize(),
            effort: CollaborationHTTPModel.lowestEffort(model: model, wire: credential.wireFormat))
    }

    // The example writer and line map take the authoring route for every user, one writer.
    static func exampleWriter() -> ExampleWriterModel {
        let writerModel = CollaborationHTTPModel(client: URLSessionHTTPClient(), route: { await lowEffortAuthoring() })
        return ExampleWriterModel(
            model: writerModel,
            name: { await lowEffortAuthoring().map { "authoring/" + exampleWriterSent($0).model } ?? "none" },
            effort: { await lowEffortAuthoring().map { exampleWriterSent($0).effort } ?? "none" })
    }

    static func exampleWriterSent(_ route: CollaborationHTTPModel.Route) -> (model: String, effort: String) {
        if let slot = BicycleCloudModels.slot(credential: route.credential, model: route.model,
                                              purpose: BicycleCloudModels.Purpose.exampleWriter) {
            return (slot.model, slot.effort?.rawValue ?? "default")
        }
        switch route.credential.wireFormat {
        case .openAIChatCompletions:
            return (route.model, route.credential.effort.wireValue ?? "none")
        case .anthropicMessages:
            return (route.model, route.effort == nil ? "default" : "thinking_off")
        case .openAIResponses, .chatGPTResponses:
            return (route.model, route.effort ?? "default")
        }
    }
}
