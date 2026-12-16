import Base
import Foundation
import Whiteboard

/// Reuses the ordinary compiler for a locally recomputed example. No model call.
public struct ExampleExperimentCompilation: Sendable {
    public let operations: [DrawOperation]
    private let drafts: [WalkScript.Draft]
    private let initial: CollaborationBoard
    public let record: ExampleRecord
    private let namespace: String

    public init?(form: ExampleForm, namespace: String) {
        guard let record = form.played().form.lowered().record,
              let compiled = CollaborationPlan.compiled(record) else { return nil }
        let scoped = CollaborationPlan.namespaced(compiled.ops, steps: compiled.drafts,
                                                  prefix: namespace, keeping: [])
        self.operations = CollaborationPlan.drawOperations(scoped.ops, board: .init(),
                                                           markingUnverified: false, graphItems: true)
        self.drafts = scoped.steps ?? []
        self.initial = CollaborationPlan.simulated(scoped.ops, on: .init()).after
        self.record = record.prefixed(namespace)
        self.namespace = namespace
    }

    public func script(drawingID: SurfaceID, document: CanvasDocument) -> WalkScript {
        var script = WalkScript.build(drafts, drawingID: drawingID, after: initial).recordingStart(from: document)
        script.record = record
        script.exampleNamespace = namespace
        script.startLine = record.opening
        return script
    }
}
