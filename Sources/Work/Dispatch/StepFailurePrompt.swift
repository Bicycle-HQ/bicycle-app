import Foundation

/// Canvas never retries or skips on its own; the sheet asks the person.
package struct StepFailurePrompt: Identifiable, Equatable {
    package enum Source: Equatable {
        case iteration
        case workflow
    }

    package let id: UUID
    package let source: Source
    package let title: String
    package let skipNote: String
    package let trace: String

    package init(id: UUID, source: Source, title: String, skipNote: String, trace: String) {
        self.id = id
        self.source = source
        self.title = title
        self.skipNote = skipNote
        self.trace = trace
    }
}
