import Base
import CanvasAssembly
import Foundation

// Every producer hands its event to `eventSink`, which plans it, records it to Activity and history, and says it at its urgency.
extension AppModel {
    /// Called once, from `init()`.
    func wireEvents() {
        eventSink = AppEventSink.make(voice: voice, manager: manager, registry: canvasRegistry,
                                      staging: stagingFactory)
    }

    var appEventSink: AppEventSink? { eventSink as? AppEventSink }
}

extension AppModel: EventSinkHost {}
